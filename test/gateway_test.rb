require "minitest/autorun"
require "minitest/mock"
require "tmpdir"
require "socket"
require_relative "../lib/free_agent/gateway/server"

class GatewayTest < Minitest::Test
  Gateway = FreeAgent::Gateway

  def test_local_singleton_streaming_and_limits
    Dir.mktmpdir do |home|
      port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }
      options = {"url" => "http://127.0.0.1:#{port}", "queue" => {"mode" => "reject"}}
      begin
        clients = 2.times.map { Thread.new { Gateway::Client.new(options, home: home).connect! } }.map(&:value)
        TCPServer.open("127.0.0.1", 0) do |server|
          producer = Thread.new do
            socket = server.accept
            headers = socket.gets("\r\n\r\n")
            socket.read(headers[/Content-Length: (\d+)/i, 1].to_i)
            socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
            socket.write("data: #{JSON.generate(choices: [{delta: {content: 'Hello'}, finish_reason: 'stop'}])}\n\n")
            socket.write("data: #{JSON.generate(usage: {prompt_tokens: 3, completion_tokens: 2}, choices: [])}\n\n")
            socket.close
          end
          cfg = {"model" => "demo", "api_base" => "http://127.0.0.1:#{server.addr[1]}", "provider" => "openai-chat",
            "rate_limit" => {"rpm" => 1}, "pricing_per_token" => {"input" => 0.01, "output" => 0.02}}
          request = ->(client, &block) { FreeAgent::Provider.new(cfg, gateway: client).request("/chat/completions", {model: "demo"}, &block) }
          deltas = []
          result = request.call(clients.first) { |delta| deltas << delta }
          producer.value
          assert_equal ["Hello"], deltas
          assert_equal 3, result.dig("usage", "prompt_tokens")
          error = assert_raises(Gateway::Error) { request.call(clients.last) }
          assert_equal "rate_limited", error.code
          assert_in_delta 60, error.seconds, 2
          db = SQLite3::Database.new(File.join(home, "gateway.sqlite3"), readonly: true)
          assert_in_delta 0.07, db.get_first_value("SELECT cost FROM requests")
          db.close
        end
      ensure
        pidfile = File.join(home, "gateway.pid")
        if File.file?(pidfile)
          Process.kill("TERM", Integer(File.read(pidfile)))
          50.times { break unless File.exist?(pidfile); sleep 0.1 }
        end
        warn File.read(File.join(home, "gateway.log")).lines.last(10).join unless passed?
      end
    end
  end
end

class GatewayLedgerTest < Minitest::Test
  Gateway = FreeAgent::Gateway

  def job(user: "1", project: "A", rules: {})
    {id: SecureRandom.uuid, scope: {"user" => user, "project" => project, "model" => "provider/model", "provider" => "provider"},
      policy: {}, rules: rules, input: 3, output: 2, cost: 0.6}
  end

  def test_project_reservations_are_atomic_and_reconcile_across_a_restart
    Dir.mktmpdir do |dir|
      path = File.join(dir, "usage.sqlite3")
      now = Time.utc(2026, 12, 31, 23, 59)
      ledger = Gateway::Ledger.new(path, clock: -> { now })
      rules = {"project" => {"cost_usd_daily" => 1}}
      attempts = 5.times.map do |i|
        Thread.new do
          item = job(user: i.to_s, rules: rules)
          ledger.acquire(item)
          item
        rescue Gateway::Error => e
          e.code
        end
      end.map(&:value)
      assert_equal 4, attempts.count("quota_exceeded")
      ledger.finish(attempts.grep(Hash).first, {cost_usd: 0.2})
      ledger.acquire(job(rules: rules))
      ledger = Gateway::Ledger.new(path, clock: -> { now })
      assert_equal "quota_exceeded", assert_raises(Gateway::Error) { ledger.acquire(job(rules: rules)) }.code
      now += 60
      ledger.acquire(job(rules: rules))
    end
  end

  def test_quota_details_cover_user_project_and_utc_rollover
    now = Time.utc(2026, 12, 29, 16)
    ledger = Gateway::Ledger.new(":memory:", clock: -> { now })
    ledger.acquire(job)
    {"cost_usd_daily" => [1, 0.6, 0.6], "tokens_monthly" => [9, 5, 5], "requests_daily" => [1, 1, 1]}.each do |key, (limit, used, requested)|
      scope = key == "tokens_monthly" ? "project" : "user"
      error = assert_raises(Gateway::Error) { ledger.acquire(job(rules: {scope => {key => limit}})) }
      reset = key.end_with?("monthly") ? Time.utc(2027, 1, 1) : Time.utc(2026, 12, 30)
      assert_equal [scope, key, limit, used, requested, reset.to_i],
        error.quota.values_at("scope", "key", "limit", "used", "requested", "reset_at")
    end
  end

  def test_waits_for_a_slot_and_removes_a_cancelled_waiter
    ledger = Gateway::Ledger.new(":memory:")
    rules = {"provider" => {"concurrency" => 1}}
    first = job(rules: rules)
    ledger.acquire(first)
    assert_raises(IOError) { ledger.acquire(job(rules: rules)) { raise IOError } }
    notifications = []
    ledger.acquire(job(rules: rules)) do |seconds|
      notifications << seconds
      ledger.finish(first, {input: 1, output: 1, cost_usd: 0.1})
    end
    assert_equal [1], notifications
  end

  def test_429_retries_once_after_delay_and_never_replays_streamed_tokens
    Dir.mktmpdir do |dir|
      server = Gateway::Server.new(dir, nil)
      item = job.merge(config: {"model" => "demo"}, body: {}, uri: URI("http://localhost"), headers: {})
      calls = 0
      transport = lambda do |*args, &block|
        calls += 1
        if calls == 1
          args.last[:retry_after] = 1
          raise FreeAgent::APIError.new(429, "")
        end
        block.call("ok")
        {"usage" => {"prompt_tokens" => 1, "completion_tokens" => 1}}
      end
      events = []
      FreeAgent::Transport.stub(:request, transport) do
        server.execute(item, ->(event, **_) { events << event })
      end
      assert_equal %w[started waiting started delta result], events
      assert_equal 2, calls
    end
  end
end

class GatewayPolicyTest < Minitest::Test
  def test_managed_mode_rejects_unsigned_user_model_and_route_changes
    Dir.mktmpdir do |dir|
      secret = SecureRandom.hex(32)
      server = FreeAgent::Gateway::Server.new(dir, secret)
      uri = "https://example.org/v1/responses"
      claims = {"identity" => {"user_id" => "trusted"}, "models" => {"demo #{uri}" => {"provider" => "openai-responses", "connection" => "shared"}},
        "exp" => Time.now.to_i + 60}
      payload = {"id" => "attempt", "uri" => uri, "config" => {}, "headers" => {}, "body" => {"model" => "demo"},
        "policy" => {"identity" => {"user_id" => "forged"}}}
      assert_equal "trusted", server.prepare(payload, claims).dig(:scope, "user")
      assert_raises(FreeAgent::Gateway::Error) { server.prepare(payload.merge("uri" => "https://example.org/other"), claims) }
      client = Rack::MockRequest.new(server)
      assert_equal 401, client.post("/healthz", input: JSON.generate(token: "invalid")).status
      assert_equal 200, client.post("/healthz", input: JSON.generate(token: JWT.encode(claims, secret, "HS256"))).status
    end
  end
end

class GatewayGroqLimitsTest < Minitest::Test
  def test_free_tier_reservations_and_cached_input_reconciliation
    Dir.mktmpdir do |dir|
      server = FreeAgent::Gateway::Server.new(dir, nil)
      payload = {"id" => "one", "uri" => "https://api.groq.com/openai/v1/chat/completions",
        "config" => {"provider" => "openai-chat", "connection" => "groq", "rate_limit" => {"tpm" => 8000, "input_tpm" => 7000}},
        "policy" => {"queue" => {"mode" => "reject"}}, "body" => {"model" => "qwen/qwen3.8-27b", "messages" => ["x" * 4601]}, "headers" => {}}
      item = server.prepare(payload, nil)
      assert_operator item[:input] + item[:output], :<=, 8000
      ledger = FreeAgent::Gateway::Ledger.new(":memory:")
      ledger.acquire(item)
      ledger.finish(item, {input: 6000, cached: 5200, output: 100})
      ledger.acquire(item.merge(id: "two"))
      payload["config"]["rate_limit"] = {"tpm" => 2000}
      small = server.prepare(payload, nil)
      assert_equal 2000, small[:input] + small[:output]
    end
  end
end
