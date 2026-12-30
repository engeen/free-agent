require "jwt"
require "rack"
require "puma"
require_relative "../provider"
require_relative "ledger"

module FreeAgent
  module Gateway
    class Server
      def initialize(home, secret)
        @secret = secret
        unless secret
          token = File.join(home, "token")
          File.write(token, SecureRandom.hex(32), perm: 0o600) unless File.file?(token)
          @token = File.read(token).strip
        end
        @ledger = Ledger.new(File.join(home, "gateway.sqlite3"))
      end

      def call(env)
        req = Rack::Request.new(env)
        headers = {"x-fa-gateway" => "1", "content-type" => "application/json", "cache-control" => "no-store"}
        return [404, headers, []] unless %w[/healthz /v1/requests].include?(req.path)
        payload = req.post? ? JSON.parse(req.body.read) : {}
        return [400, headers, []] unless payload.is_a?(Hash)
        token = payload.delete("token") || env["HTTP_AUTHORIZATION"].to_s.delete_prefix("Bearer ")
        return [401, headers, []] unless token.is_a?(String)
        if @secret
          claims = JWT.decode(token, @secret, true, algorithm: "HS256", required_claims: %w[exp identity models]).first
        elsif !Rack::Utils.secure_compare(token, @token)
          return [401, headers, []]
        end
        return [200, headers, ['{"ready":true}']] if req.path == "/healthz"
        return [404, headers, []] unless req.post? && req.path == "/v1/requests"
        job = prepare(payload, claims)
        headers.merge!("content-type" => "text/event-stream", "x-accel-buffering" => "no")
        stream = Enumerator.new do |out|
          send_event = lambda do |event, **data|
            out << "event: #{event}\ndata: #{JSON.generate(data.merge(event: event))}\n\n"
          end
          execute(job, send_event)
        end
        [200, headers, stream]
      rescue JWT::DecodeError, Error
        [401, {"x-fa-gateway" => "1"}, []]
      rescue ArgumentError, JSON::ParserError, KeyError, TypeError
        [400, {}, []]
      end

      def prepare(payload, claims)
        config = payload.fetch("config")
        body = payload["body"]&.dup
        model = body&.fetch("model", nil) || config.fetch("model")
        uri = URI(payload.fetch("uri"))
        policy = claims || payload.fetch("policy")
        if claims
          raise Error.new("unauthorized") unless body && body["model"] == model
          config = claims.fetch("models").fetch("#{model} #{uri}") { raise Error.new("unauthorized") }
        end
        raise Error.new("unauthorized") unless uri.is_a?(URI::HTTPS) || (uri.is_a?(URI::HTTP) && %w[localhost 127.0.0.1 ::1].include?(uri.hostname))
        identity = policy.fetch("identity", {})
        provider = config["connection"] || config["api_base"] || uri.host
        scope = {"provider" => provider, "model" => "#{provider}/#{model}", "user" => identity.fetch("user_id", "local").to_s,
          "project" => identity["project_id"]&.to_s}
        quota = policy.fetch("quota", {})
        rules = {"provider" => policy.fetch("provider_limits", {}), "model" => config.fetch("rate_limit", {}),
          "user" => policy.fetch("user_limits", {}).merge(quota.fetch("user", {})),
          "project" => policy.fetch("project_limits", {}).merge(quota.fetch("project", {}))}
        bytes = body ? JSON.generate(body).bytesize : 0
        # Estimate chat tokens for admission. Keep the larger byte-based USD reserve.
        input = (bytes / 3.0).ceil
        output = 0
        if body && !%w[embeddings image_edit decisions].include?(config["operation"])
          cap = {"openai-responses" => "max_output_tokens", "openai-chat" => "max_completion_tokens", "anthropic" => "max_tokens"}.fetch(config.fetch("provider"))
          output = body[cap] || body["max_tokens"] || policy["max_output_tokens"]
          unless output
            # A default completion allowance must fit even on small free tiers.
            available = rules.values.flat_map { |rule| [rule["output_tpm"], rule["tpm"] && rule["tpm"] - input] }.compact
            output = [[4096, *available].min, 1].max
          end
          body[cap] ||= output unless body["max_tokens"] || rules.values.all? { |rule| rule.keys.none? { |key| key.match?(/cost|tokens|tpm|tpd/) } }
        end
        rates = config["pricing_per_token"] || Usage::PRICES["#{config['api_base']}/#{model}"] || Usage::PRICES[model]
        cost = 0 unless body
        if body && rates && !%w[image_edit decisions].include?(config["operation"])
          prices = [rates, rates["long"]].compact
          cost = bytes * prices.flat_map { |r| r.values_at("input", "cache_write", "cached_input", "image_input") }.compact.max +
            output * prices.map { |r| r.fetch("output", 0) }.max
        end
        {id: payload.fetch("id"), uri: uri, body: body, config: config.merge("model" => model),
          headers: payload.fetch("headers").slice("Content-Type", "Authorization", "x-api-key", "anthropic-version"),
          scope: scope, rules: rules, policy: policy, input: input, output: output, cost: cost}
      end

      def execute(job, send_event)
        retries ||= 0
        elapsed = @ledger.acquire(job) { |seconds| send_event.call("waiting", seconds: seconds) }
        active = true
        send_event.call("started", waited_ms: (elapsed * 1000).round)
        outcome = {}
        response = Transport.request(job[:uri], job[:headers], job[:body], job[:config], outcome) do |text|
          send_event.call("delta", text: text)
        end
        usage = response["usage"]
        counts = usage && !usage.empty? ? Usage.calculate(job[:config], usage) : {}
        @ledger.finish(job, counts, state: counts.empty? ? "uncertain" : "complete")
        active = false
        send_event.call("result", response: response, status: outcome[:status], usage: counts)
      rescue Error => e
        send_event.call("error", code: e.code, seconds: e.seconds, quota: e.quota)
      rescue APIError => e
        seconds = e.status == 429 ? (outcome[:retry_after] || 60) : nil
        error = outcome[:response]["error"] if outcome[:response].is_a?(Hash)
        quota = error.is_a?(Hash) && error["code"] == "insufficient_quota"
        @ledger.finish(job, {input: 0, output: 0, cost_usd: 0}, state: "rejected", cooldown: seconds)
        active = false
        if seconds && !quota && retries < 2
          queue = job[:policy].fetch("queue", {})
          if queue.fetch("mode", "wait") != "reject" && (queue["mode"] == "wait_forever" || elapsed + seconds <= queue.fetch("max_wait_seconds", 120))
            job = job.merge(id: "#{job[:id]}-retry", queued_at: Process.clock_gettime(Process::CLOCK_MONOTONIC) - elapsed)
            retries += 1
            retry
          end
        end
        code = if quota
          "quota_exceeded"
        elsif seconds
          "rate_limited"
        else
          "provider_error"
        end
        send_event.call("error", code: code, seconds: seconds, status: e.status, quota: ({"scope" => "provider"} if quota),
          context_limit: e.message.match?(/context_length_exceeded|context window|prompt is too long/i))
      rescue IOError, SocketError, SystemCallError, Timeout::Error, JSON::ParserError, OpenSSL::SSL::SSLError
        send_event.call("error", code: "provider_error")
      ensure
        @ledger.finish(job, {}, state: "uncertain") if active
      end
    end
  end
end
