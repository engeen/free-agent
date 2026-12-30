require "time"
require "base64"
require "securerandom"
require_relative "usage"
require_relative "connections"

module FreeAgent
  class Audit
    def self.for(session)
      turn = ENV["FREE_AGENT_AUDIT_TURN"]
      return unless turn && /\A[0-9a-f-]{36}\z/.match?(turn)
      new(session.file("audit-#{turn}.jsonl"))
    end

    def initialize(path)
      @path = path
      login, key = ENV.values_at("FREE_BOT_PROVIDER_LOGIN", "FREE_BOT_PROVIDER_KEY")
      @secrets = [key, login].compact.reject(&:empty?)
      @secrets.unshift(Base64.strict_encode64("#{login}:#{key}")) if login && key
      Connections.entries.each_value do |entry|
        key, login = entry.values_at("api_key", "login")
        @secrets.concat([key, login].compact.reject(&:empty?))
        @secrets.unshift(Base64.strict_encode64("#{login}:#{key}")) if login && key
      end
    end

    def action(type, data)
      append(kind: type, data: data) if %w[model_call tool_start tool_end restart].include?(type)
    end

    def request(uri, body, cfg)
      id = SecureRandom.uuid
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      model = body&.dig(:model) || cfg["model"]
      append(kind: "request", id: id, endpoint: "#{uri.scheme}://#{uri.authority}#{uri.path}",
             method: body ? "POST" : "GET", model: model, request: body)
      outcome = {}
      begin
        response = yield outcome
        outcome[:response] = response
        outcome[:model] = response["model"] if response["model"].is_a?(String)
        usage = response["usage"]
        outcome[:usage] = Usage.calculate(cfg.merge("model" => model), usage) if usage && !usage.empty?
        response
      rescue StandardError => e
        outcome[:error] = e.class.name
        raise
      ensure
        outcome[:duration_ms] = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
        if outcome.delete(:admission_denied)
          append(kind: "gateway_denied", id: id, data: outcome[:response])
        else
          append(**outcome, kind: "response", id: id)
        end
      end
    end

    private

    def append(**event)
      line = JSON.generate(clean(event.merge(time: Time.now.utc.iso8601(6))))
      File.open(@path, "a", 0o600) { |file| file.puts(line) }
    end

    def clean(value)
      case value
      when Hash
        return "[REDACTED]" if value["type"].to_s.match?(/reasoning|thinking/)
        value.reject { |k, _| k.to_s.match?(/reasoning|thinking|encrypted_content|authorization|api[_-]?key|password|access_token|refresh_token/i) }
             .transform_values { |v| clean(v) }
      when Array then value.map { |v| clean(v) }
      when String
        @secrets.reduce(value) do |text, key|
          text.gsub(key) { "[REDACTED]" }
        end
      else value
      end
    end
  end
end
