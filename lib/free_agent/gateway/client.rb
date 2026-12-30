require "net/http"
require "securerandom"
require "fileutils"
require "json"
require "uri"
require "rbconfig"

module FreeAgent
  module Gateway
    class Error < StandardError
      attr_reader :code, :seconds, :quota

      def initialize(code, seconds = nil, quota: nil)
        @code, @seconds, @quota = code, seconds, quota
        super(case code
        when "rate_limited" then "Rate limited. Retry in #{seconds} seconds."
        when "quota_exceeded"
          if quota && quota["key"]
            "Quota exceeded (#{quota["scope"]}, #{quota["key"]}). Used #{quota["used"]} of #{quota["limit"]}, requested #{quota["requested"]}."
          elsif quota && quota["scope"] == "provider"
            "Provider quota exhausted. Check the provider account."
          else
            "Quota exhausted. Check your budget or retry after reset."
          end
        when "request_too_large" then "Request exceeds the token limit. Shorten the input or lower the output limit."
        when "unpriced" then "Cannot reserve a budget for this model. Check pricing."
        when "unauthorized" then "Gateway authorization failed."
        when "provider_error" then "The upstream provider failed."
        else "Gateway unavailable."
        end)
      end
    end

    class Client
      DEFAULT = "http://127.0.0.1:7842"

      def self.home
        File.expand_path(ENV.fetch("FA_GATEWAY_HOME", "~/.free-agent/gateway"))
      end

      def initialize(options, events: nil, token: ENV["FA_GATEWAY_TOKEN"], home: self.class.home)
        @options, @events, @token, @home = options, events, token, home
        @url = URI(options.fetch("url", DEFAULT))
        @local = %w[127.0.0.1 localhost ::1].include?(@url.hostname)
        unless @url.is_a?(URI::HTTP) && (@local || @url.is_a?(URI::HTTPS)) && @url.host && !@url.userinfo && !@url.query && !@url.fragment && ["", "/"].include?(@url.path)
          raise ArgumentError, "Gateway requires a loopback or HTTPS origin"
        end
      end

      def connect!(signing_key: nil)
        return self if ready?
        raise Error.new("unavailable") unless @local && @options.fetch("autostart", true)
        FileUtils.mkdir_p(@home, mode: 0o700)
        File.open(File.join(@home, "startup.lock"), "w", 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          return self if ready?
          log = File.open(File.join(@home, "gateway.log"), "a", 0o600)
          env = ENV.to_h.slice("PATH", "HOME", "GEM_HOME", "GEM_PATH", "SSL_CERT_FILE", "SSL_CERT_DIR")
          env.merge!("FA_GATEWAY_HOME" => @home, "FA_GATEWAY_SECRET" => signing_key,
            "FA_GATEWAY_PORT" => @url.port.to_s, "FA_GATEWAY_HOST" => @url.hostname)
          pid = Process.spawn(env, RbConfig.ruby, File.expand_path("../../../bin/fa-gateway", __dir__), "serve",
            unsetenv_others: true, pgroup: true, in: File::NULL, out: log, err: log, chdir: @home)
          log.close
          child = Process.detach(pid)
          80.times do
            sleep 0.1
            return self if ready?
            break unless child.alive?
          end
          raise Error.new("unavailable")
        end
      end

      def ready?
        case status
        when :ready then true
        when :unauthorized then raise Error.new("unauthorized")
        when :unavailable then raise Error.new("unavailable")
        else false
        end
      end

      def status
        response = http(2).post("/healthz", JSON.generate(token: token), "Content-Type" => "application/json")
        return :unavailable unless response["X-FA-Gateway"] == "1"
        case response.code
        when "200" then :ready
        when "401", "403" then :unauthorized
        else :unavailable
        end
      rescue Errno::ECONNREFUSED
        :stopped
      rescue SystemCallError, SocketError, Timeout::Error, IOError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse
        :unavailable
      end

      def request(cfg, uri, headers, body, outcome, &listener)
        policy = @options.slice("max_output_tokens", "identity", "quota", "queue", "provider_limits", "user_limits", "project_limits")
        payload = {token: token, id: SecureRandom.uuid, uri: uri.to_s, body: body, headers: headers,
          config: cfg.slice("provider", "api_base", "model", "connection", "pricing_per_token", "operation", "rate_limit", "stream_idle_timeout_ms"),
          policy: policy}
        req = Net::HTTP::Post.new("/v1/requests", {"Content-Type" => "application/json"})
        req.body = JSON.generate(payload)
        buffer = +"".b
        result = nil
        started = false
        http(cfg.fetch("stream_idle_timeout_ms", 300_000) / 1000.0 + 10).request(req) do |res|
          raise Error.new("unauthorized") if res.code == "401"
          raise Error.new("unavailable") unless res.code == "200"
          res.read_body do |chunk|
            buffer << chunk.b
            while (pos = buffer.index("\n\n"))
              data = JSON.parse(buffer.slice!(0, pos + 2).split("data: ", 2).last)
              case data.delete("event")
              when "waiting" then @events&.call("gateway_waiting", data.merge("model" => cfg["model"]))
              when "started"
                started = true
                @events&.call("gateway_started", data)
              when "delta" then listener&.call(data.fetch("text"))
              when "result"
                outcome[:status] = data.fetch("status")
                result = data.fetch("response")
              when "error"
                outcome[:admission_denied] = true unless started
                outcome[:status] = data["status"]
                outcome[:response] = data
                if data["context_limit"] || [400, 422].include?(data["status"])
                  raise APIError.new(data["status"], data["context_limit"] ? "context_length_exceeded" : "Provider rejected request")
                end
                raise Error.new(data.fetch("code"), data["seconds"], quota: data["quota"])
              end
            end
          end
        end
        result || raise(Error.new("unavailable"))
      rescue IOError, SocketError, SystemCallError, Timeout::Error, JSON::ParserError, OpenSSL::SSL::SSLError
        raise Error.new("unavailable")
      end

      private

      def token
        path = File.join(@home, "token")
        @token || (File.read(path).strip if @local && File.file?(path))
      end

      def http(timeout)
        Net::HTTP.new(@url.hostname, @url.port, nil).tap do |conn|
          conn.use_ssl = @url.scheme == "https"
          conn.open_timeout = 2
          conn.read_timeout = timeout
          conn.max_retries = 0
        end
      end
    end
  end
end
