require "sqlite3"
require_relative "client"
require_relative "../usage"

module FreeAgent
  module Gateway
    class Ledger
      WINDOWS = {"rpm" => 60, "rph" => 3600, "rpd" => 86400, "tpm" => 60, "tpd" => 86400,
        "input_tpm" => 60, "output_tpm" => 60}.freeze
      COLUMNS = {"input_tpm" => "input", "output_tpm" => "output", "tpm" => "input+output", "tpd" => "input+output"}.freeze
      QUOTAS = {"cost_usd" => "cost", "tokens" => "input+output", "requests" => "1"}.freeze

      def initialize(path, clock: -> { Time.now.utc })
        @clock = clock
        @db = SQLite3::Database.new(path)
        @db.execute_batch <<~SQL
          PRAGMA journal_mode=WAL;
          CREATE TABLE IF NOT EXISTS requests (
            id TEXT PRIMARY KEY, provider TEXT, model TEXT, user TEXT, project TEXT,
            at REAL, state TEXT, input INTEGER, output INTEGER, cost REAL
          );
          CREATE INDEX IF NOT EXISTS requests_at ON requests(at);
          CREATE INDEX IF NOT EXISTS requests_user ON requests(user,at);
          CREATE INDEX IF NOT EXISTS requests_project ON requests(project,at);
          CREATE INDEX IF NOT EXISTS requests_provider ON requests(provider,at);
          CREATE INDEX IF NOT EXISTS requests_model ON requests(model,at);
          CREATE TABLE IF NOT EXISTS cooldowns (model TEXT PRIMARY KEY, until_at REAL);
          UPDATE requests SET state='uncertain' WHERE state='active';
        SQL
        unless @db.table_info("requests").any? { |column| column["name"] == "cached" }
          @db.execute("ALTER TABLE requests ADD COLUMN cached INTEGER NOT NULL DEFAULT 0")
        end
        @mutex = Mutex.new
        @queue = []
        @rotation = []
      end

      def acquire(job)
        policy = job.fetch(:policy)
        queue = policy.fetch("queue", {})
        mode = queue.fetch("mode", "wait")
        max_wait = queue.fetch("max_wait_seconds", 120)
        started = job[:queued_at] ||= Process.clock_gettime(Process::CLOCK_MONOTONIC)
        notify_at = 0
        loop do
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
          delay = @mutex.synchronize do
            raise Error.new("duplicate") if @db.get_first_value("SELECT 1 FROM requests WHERE id=?", [job[:id]])
            now = @clock.call
            wait = delay_for(job, now)
            if elapsed > max_wait + 0.1 && mode == "wait" && @queue.include?(job)
              raise Error.new("rate_limited", [wait.ceil, 1].max)
            end
            if wait <= 0 && eligible?(job, now)
              @db.execute("INSERT INTO requests (id,provider,model,user,project,at,state,input,output,cost) VALUES (?,?,?,?,?,?,'active',?,?,?)",
                [job[:id], *job[:scope].values_at("provider", "model", "user", "project"), now.to_f, *job.values_at(:input, :output, :cost)])
              user = job[:scope]["user"]
              @rotation.delete(user)
              @rotation << user
              return elapsed
            end
            wait = [wait.ceil, 1].max
            if mode == "reject" || (mode != "wait_forever" && (elapsed >= max_wait || wait > max_wait - elapsed + 1))
              raise Error.new("rate_limited", wait)
            end
            unless @queue.include?(job)
              user = job[:scope]["user"]
              if @queue.size >= queue.fetch("max_size", 100) || @queue.count { |j| j[:scope]["user"] == user } >= queue.fetch("max_per_user", 10)
                raise Error.new("rate_limited", wait)
              end
              @rotation << user unless @rotation.include?(user)
              @queue << job
            end
            wait
          end
          if elapsed >= notify_at
            yield delay
            notify_at = elapsed + [delay, 5].min
          end
          sleep 0.2
        end
      ensure
        @mutex.synchronize do
          @queue.delete(job)
          @rotation.select! { |user| @queue.any? { |item| item[:scope]["user"] == user } }
        end
      end

      def finish(job, usage, state: "complete", cooldown: nil)
        @mutex.synchronize do
          @db.transaction do
            @db.execute("UPDATE requests SET state=?,cached=?,input=COALESCE(?,input),output=COALESCE(?,output),cost=COALESCE(?,cost) WHERE id=? AND state='active'",
              [state, usage.fetch(:cached, 0), usage[:input], usage[:output], usage[:cost_usd], job[:id]])
            if cooldown
              @db.execute("INSERT INTO cooldowns VALUES (?,?) ON CONFLICT(model) DO UPDATE SET until_at=max(until_at,excluded.until_at)", [job[:scope]["model"], @clock.call.to_f + cooldown])
            end
          end
        end
      end

      private

      def eligible?(job, now)
        return true if @queue.empty?
        heads = @queue.group_by { |j| j[:scope]["user"] }
        candidates = @rotation.filter_map { |user| heads[user]&.first }
        candidates << job unless heads.key?(job[:scope]["user"])
        candidates.find do |candidate|
          delay_for(candidate, now) <= 0
        rescue Error
          false
        end.equal?(job)
      end

      def delay_for(job, now)
        scope = job.fetch(:scope)
        wait = @db.get_first_value("SELECT until_at FROM cooldowns WHERE model=?", [scope["model"]]).to_f - now.to_f
        job.fetch(:rules).each do |column, rules|
          next if rules.empty? || !scope[column]
          value = scope[column]
          if rules["concurrency"]
            active = @db.get_first_value("SELECT count(*) FROM requests WHERE #{column}=? AND state='active'", [value])
            wait = [wait, 1].max if active >= rules["concurrency"]
          end
          rules.each do |key, limit|
            next if key == "concurrency"
            if (window = WINDOWS[key])
              metric = COLUMNS.fetch(key, "1")
              size = amount(metric, job)
              raise Error.new("request_too_large") if size > limit
              billed = metric
              if scope["provider"] == "groq" && %w[model provider].include?(column) && metric.start_with?("input")
                billed = "#{metric}-cached"
              end
              rows = @db.execute("SELECT at,#{billed} FROM requests WHERE #{column}=? AND at>? ORDER BY at", [value, now.to_f - window])
              excess = rows.sum(&:last) + size - limit
              rows.each do |at, used|
                break if excess <= 0
                wait = [wait, at + window - now.to_f].max
                excess -= used
              end
            else
              metric, period = key.match(/\A(cost_usd|tokens|requests)_(daily|monthly)\z/)&.captures
              raise Error.new("invalid_policy") unless metric
              start = Time.utc(now.year, now.month, period == "daily" ? now.day : 1)
              expr = QUOTAS.fetch(metric)
              used = @db.get_first_value("SELECT sum(#{expr}) FROM requests WHERE #{column}=? AND at>=? AND state!='rejected'", [value, start.to_f])
              requested = amount(expr, job)
              if used.to_f + requested > limit
                reset = if period == "daily"
                  start + 86_400
                elsif start.month == 12
                  Time.utc(start.year + 1, 1, 1)
                else
                  Time.utc(start.year, start.month + 1, 1)
                end
                raise Error.new("quota_exceeded", quota: {
                  "scope" => column, "key" => key, "limit" => limit, "used" => used || 0,
                  "requested" => requested, "reset_at" => reset.to_i
                })
              end
            end
          end
        end
        wait
      end

      def amount(metric, job)
        case metric
        when "1" then 1
        when "input+output" then job[:input] + job[:output]
        when "input" then job[:input]
        when "output" then job[:output]
        when "cost" then job[:cost] || raise(Error.new("unpriced"))
        end
      end
    end
  end
end
