require "json"
require "net/http"
require "uri"
require_relative "audit"
require_relative "connections"
require_relative "bash"
require_relative "stream"
require_relative "settings"
require_relative "services"
require_relative "response_socket"

module FreeAgent
  class APIError < StandardError
    attr_reader :status
    def initialize(status, message)
      @status = status
      super("HTTP #{status}: #{message}")
    end
  end

  # Keep Responses-style items on disk so a session can move between API formats.
  class Provider
    attr_reader :cfg

    def initialize(cfg, inbox: nil, audit: nil, extra_tools: [])
      @extra_tools = extra_tools
      @audit = audit
      @inbox = inbox
      @cfg = Services.resolve(cfg) if cfg["provider"]
      @cfg ||= cfg
    end

    def self.consultation_tools(cfg, extra_tools)
      names = extra_tools.map { |schema| schema.fetch(:name) }
      names << "bash" if cfg.fetch("bash_enabled", true)
      names << "attach_file" if cfg["context_mode"] == "programmatic"
      names
    end

    def complete(items, instructions, tools: true, &listener)
      protocol = cfg.fetch("provider")
      schemas = [{name: "ask_user", description: "Pause for the user when missing information materially changes the task. Ask one specific question; optionally suggest short answers. Call this tool alone.",
        parameters: {type: "object", properties: {question: {type: "string"}, choices: {type: "array", maxItems: 6, items: {type: "string"}}},
          required: ["question"], additionalProperties: false}}]
      if cfg["context_mode"] == "programmatic"
        schemas << {name: "attach_file", description: "After creating a requested PNG, CSV, JSON, Markdown or text file with Bash, call this tool to attach it to the user reply. A sandbox link alone does not deliver a file.",
          parameters: {type: "object", properties: {filename: {type: "string", description: "File in the /workspace root"}},
            required: ["filename"], additionalProperties: false}}
      end
      schemas.concat(@extra_tools)
      schemas << Bash::SCHEMA if cfg.fetch("bash_enabled", true)
      catalog = cfg.fetch("model_catalog", {})
      if catalog.any?
        schema = {name: "ask_model", description: "Ask a configured model a self-contained question. " +
          catalog.map { |id, entry| "#{id}: #{entry['label']} (#{entry['model']}, #{entry.fetch('operation', 'chat')})" }.join(", "),
          parameters: {type: "object", properties: {profile: {type: "string", enum: catalog.keys}, prompt: {type: "string"},
            files: {type: "array", maxItems: 5, items: {type: "string"}, description: "attachment:1 etc. or a file in the /workspace root. Image edits default to the most recent images."},
            output_filename: {type: "string", description: "Optional text, Markdown, CSV or JSON filename for the response"}},
            required: %w[profile prompt], additionalProperties: false}}
        available = self.class.consultation_tools(cfg, @extra_tools)
        if available.any?
          schema[:parameters][:properties][:tools] = {type: "array", items: {type: "string", enum: available},
            description: "For text consultations, select the tools needed for this subtask. Omit or pass [] for no tools."}
        end
        if catalog.values.any? { |entry| entry["operation"] == "decisions" }
          schema[:parameters][:properties].merge!(
            evidence: {type: "string", description: "Decisions: material to evaluate. Put the question in prompt. Images may be supplied via files."},
            choices: {type: "array", items: {type: "string"}, description: "Decisions: distinct alternatives for a choice question"},
            levels: {type: "array", minItems: 2, maxItems: 10, items: {type: "string"}, description: "Decisions: ordered criteria for a score. Omit both choices and levels for a predicate."})
        end
        schemas << schema
      end
      schemas.select! { |schema| tools.include?(schema.fetch(:name)) } if tools.is_a?(Array)
      case protocol
      when "openai-responses"
        suffix = "/responses"
        body = {model: cfg.fetch("model"), input: items, instructions: instructions,
                tools: schemas.map { |schema| schema.merge(type: "function", strict: false) }, store: false}
        body[:reasoning] = {effort: cfg["reasoning_effort"]} if cfg["reasoning_effort"]
      when "openai-chat"
        suffix = "/chat/completions"
        body = {model: cfg.fetch("model"), messages: [{"role" => "system", "content" => instructions}] + chat(items),
                tools: schemas.map { |schema| {type: "function", function: schema} }}
        body.merge!(cfg.fetch("request_extra", {}).transform_keys(&:to_sym))
      when "anthropic"
        suffix = "/messages"
        messages = anthropic(items)
        body = {model: cfg.fetch("model"), system: instructions, messages: messages,
                tools: schemas.map { |schema| {name: schema[:name], description: schema[:description], input_schema: schema[:parameters]} },
                max_tokens: cfg.fetch("max_output_tokens", 8192)}
      else
        raise ArgumentError, "Unknown provider #{protocol}"
      end
      if cfg["service"] == "vertex-claude"
        model = URI.encode_www_form_component(body.delete(:model))
        suffix = "/publishers/anthropic/models/#{model}:streamRawPredict"
        body[:anthropic_version] = "vertex-2023-10-16"
      end
      body.delete(:tools) unless tools && schemas.any?
      body[:stream] = true
      body[:stream_options] = {include_usage: true} if protocol == "openai-chat"
      raw = request(suffix, body, steerable: tools && protocol == "openai-responses", &listener)
      [*decode(protocol, raw), raw["_earlier_usage"]]
    end

    def request(suffix, body = nil, steerable: false, &listener)
      anthropic = cfg["provider"] == "anthropic"
      official = anthropic ? "https://api.anthropic.com/v1" : "https://api.openai.com/v1"
      base = cfg.fetch("api_base", official).delete_suffix("/")
      uri = URI(base + suffix)
      raise ArgumentError, "Expected an HTTP endpoint" unless uri.is_a?(URI::HTTP)
      headers = {"Content-Type" => "application/json"}
      headers["anthropic-version"] = "2023-06-01" if anthropic
      if ENV.key?(Connections::ENV_NAME)
        unless uri.is_a?(URI::HTTPS) || %w[localhost 127.0.0.1 ::1].include?(uri.hostname)
          raise ArgumentError, "Use HTTPS to send credentials"
        end
        headers.merge!(Connections.authorization(cfg, base))
      elsif %w[vertex vertex-claude].include?(cfg["service"])
        headers["Authorization"] = "Bearer #{Services.google_token}"
      elsif cfg["auth"] != "none"
        variable = cfg["api_key_env"]
        variable ||= anthropic ? "ANTHROPIC_API_KEY" : "OPENAI_API_KEY" if base == official
        key = ENV[variable] if variable
        key ||= Settings.read("auth.json")["#{cfg.fetch('provider')} #{base}"]
        raise ArgumentError, "Set #{variable} or run free-agent login for #{uri.host}" if variable && !key
        if key
          raise ArgumentError, "Use HTTPS to send credentials" unless uri.is_a?(URI::HTTPS) || %w[localhost 127.0.0.1 ::1].include?(uri.hostname)
          headers[anthropic ? "x-api-key" : "Authorization"] = anthropic ? key : "Bearer #{key}"
        end
      end
      if ENV["FREE_BOT_PROVIDER_LOGIN"] && cfg["api_key_env"] == "FREE_BOT_PROVIDER_KEY"
        require "base64"
        headers.delete("x-api-key")
        headers["Authorization"] = "Basic " + Base64.strict_encode64("#{ENV.fetch('FREE_BOT_PROVIDER_LOGIN')}:#{key}")
      end
      if steerable && @inbox && !@inbox.ws_disabled && ResponseSocket.enabled?(cfg, uri)
        begin
          timeout = cfg.fetch("stream_idle_timeout_ms", 300_000) / 1000.0
          return ResponseSocket.new(uri, @inbox, timeout).complete(headers, body, &listener)
        rescue ResponseSocket::Unavailable => e
          @inbox.ws_disabled = true
          warn "#{e.message}; continuing over HTTP"
        end
      end
      attempt = 0
      begin
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.is_a?(URI::HTTPS)
        http.open_timeout = 15
        http.read_timeout = cfg.fetch("stream_idle_timeout_ms", 300_000) / 1000.0
        req = (body ? Net::HTTP::Post : Net::HTTP::Get).new(uri.request_uri, headers)
        req.body = JSON.generate(body) if body
        operation = lambda do |outcome|
          http.request(req) do |res|
            outcome[:status] = res.code.to_i
            unless res.is_a?(Net::HTTPSuccess)
              begin
                outcome[:response] = JSON.parse(res.body.to_s)
              rescue JSON::ParserError
                outcome[:response] = res.body.to_s
              end
              raise APIError.new(res.code.to_i, res.body.to_s[0, 1000])
            end
            if res["content-type"].to_s.include?("text/event-stream")
              stream = Stream.new(cfg.fetch("provider"), &listener)
              res.read_body { |chunk| stream.feed(chunk) }
              break stream.finish
            end
            break JSON.parse(res.body)
          end
        end
        @audit ? @audit.request(uri, body, cfg, &operation) : operation.call({})
      rescue IOError, SystemCallError, SocketError, Timeout::Error, APIError => e
        raise if e.is_a?(APIError) && !([408, 429].include?(e.status) || e.status >= 500)
        raise if attempt >= cfg.fetch("request_max_retries", 4)
        sleep [0.25 * 2**attempt, 5].min
        attempt += 1
        retry
      end
    end

    def decode(protocol, raw)
      usage = raw.fetch("usage", {})
      case protocol
      when "openai-responses"
        raise IOError, "Provider failed: #{raw['error']}" if raw["error"] || raw["status"] == "failed"
        output = raw.fetch("output").reject { |i| i["type"] == "reasoning" && !i["encrypted_content"] }
        incomplete = raw["status"] == "incomplete"
      when "openai-chat"
        choice = raw.fetch("choices").fetch(0)
        msg = choice.fetch("message")
        raise IOError, "Model declined: #{msg['refusal']}" if msg["refusal"]
        output = []
        output << message(msg["content"]) unless msg["content"].to_s.empty?
        Array(msg["tool_calls"]).each do |call|
          output << call.fetch("function").merge("type" => "function_call", "call_id" => call.fetch("id"))
        end
        incomplete = choice["finish_reason"] == "length"
      when "anthropic"
        output = raw.fetch("content").filter_map do |b|
          case b["type"]
          when "text" then message(b.fetch("text"))
          when "tool_use" then {"type" => "function_call", "call_id" => b.fetch("id"), "name" => b.fetch("name"),
                                "arguments" => JSON.generate(b.fetch("input"))}
          end
        end
        incomplete = raw["stop_reason"] == "max_tokens"
      end
      [output, usage, incomplete]
    end

    def message(text)
      {"type" => "message", "role" => "assistant", "content" => [{"type" => "output_text", "text" => text}]}
    end

    def chat(items)
      messages = []
      items.each do |item|
        case item["type"]
        when "function_call"
          messages << {"role" => "assistant", "content" => nil} unless messages.last&.fetch("role") == "assistant"
          (messages.last["tool_calls"] ||= []) << {"type" => "function", "id" => item.fetch("call_id"),
                                                  "function" => item.slice("name", "arguments")}
        when "function_call_output"
          messages << {"role" => "tool", "tool_call_id" => item.fetch("call_id"), "content" => item.fetch("output")}
        when "message", nil
          content = item.fetch("content")
          if content.is_a?(Array)
            content = content.map do |part|
              if part["type"] == "input_image"
                {"type" => "image_url", "image_url" => {"url" => part.fetch("image_url")}}
              elsif part["type"] == "input_file"
                url = part.fetch("file_data")
                if url.start_with?("data:application/pdf;")
                  {"type" => "file", "file" => part.slice("filename", "file_data")}
                else
                  text = Base64.strict_decode64(url.split(",", 2).fetch(1)).force_encoding("UTF-8")
                  raise ArgumentError, "Expected a UTF-8 text file" unless text.valid_encoding?
                  {"type" => "text", "text" => "#{part.fetch('filename')}:\n#{text}"}
                end
              else
                {"type" => "text", "text" => part["text"] || part["refusal"] || ""}
              end
            end
          end
          messages << {"role" => item.fetch("role"), "content" => content}
        end
      end
      messages
    end

    def anthropic(items)
      messages = []
      chat(items).each do |msg|
        role = msg["role"] == "assistant" ? "assistant" : "user"
        blocks = case msg["role"]
        when "tool"
          [{"type" => "tool_result", "tool_use_id" => msg["tool_call_id"], "content" => msg["content"]}]
        else
          parts = msg["content"]
          parts = parts.to_s.empty? ? [] : [{"type" => "text", "text" => parts}] unless parts.is_a?(Array)
          parts.map do |p|
            if p["type"] == "file"
              next {type: "document", title: p.dig("file", "filename"), source: {type: "base64", media_type: "application/pdf", data: p.dig("file", "file_data").split(",", 2).fetch(1)}}
            end
            next p unless p["type"] == "image_url"
            url = p.dig("image_url", "url")
            match = %r{\Adata:([^;]+);base64,(.+)\z}m.match(url)
            source = match ? {type: "base64", media_type: match[1], data: match[2]} : {type: "url", url: url}
            {type: "image", source: source}
          end + Array(msg["tool_calls"]).map do |c|
            {type: "tool_use", id: c["id"], name: c.dig("function", "name"), input: JSON.parse(c.dig("function", "arguments"))}
          end
        end
        messages << {role: role, content: []} unless messages.last&.fetch(:role) == role
        messages.last[:content].concat(blocks)
      end
      messages
    end
  end
end
