require "json"

module FreeAgent
  # Each SSE event may cross HTTP chunks, including in the middle of a UTF-8 character.
  class Stream
    def initialize(protocol, &listener)
      @protocol = protocol
      @listener = listener
      @buffer = +"".b
      @data = []
      @calls = {}
      @content = +""
      @usage = {}
      @blocks = []
    end

    def feed(chunk)
      @buffer << chunk.b
      while (pos = @buffer.index("\n"))
        line = @buffer.slice!(0, pos + 1).chomp.force_encoding("UTF-8")
        if line.empty?
          dispatch
        elsif line.start_with?("data:")
          @data << line.delete_prefix("data:").sub(/\A /, "")
        end
      end
    end

    def finish
      feed("\n\n") unless @buffer.empty? && @data.empty?
      raise IOError, "Incomplete event stream" unless @complete
      @response
    end

    private

    def dispatch
      return if @data.empty?
      payload = @data.join("\n")
      @data.clear
      return if payload == "[DONE]"
      e = JSON.parse(payload)
      raise IOError, "Model stream error: #{e['error']}" if e["error"]
      case @protocol
      when "openai-responses"
        case e["type"]
        when "response.output_text.delta" then @listener&.call(e.fetch("delta"))
        when "response.completed", "response.incomplete" then @complete, @response = true, e.fetch("response")
        when "response.failed" then raise IOError, "Response failed: #{e.dig('response', 'error')}"
        end
      when "openai-chat"
        @model ||= e["model"]
        @usage.merge!(e.fetch("usage", {}) || {})
        Array(e["choices"]).each do |c|
          next if c.fetch("index", 0) != 0
          delta = c.fetch("delta", {})
          if (part = delta["content"])
            @content << part
            @listener&.call(part)
          end
          raise IOError, "Model declined: #{delta['refusal']}" if delta["refusal"]
          Array(delta["tool_calls"]).each do |call|
            entry = (@calls[call.fetch("index")] ||= {"function" => {"name" => +"", "arguments" => +""}})
            entry["id"] = call["id"] if call["id"]
            %w[name arguments].each { |k| entry["function"][k] << call.dig("function", k).to_s }
          end
          next unless c["finish_reason"]
          msg = {"content" => @content, "tool_calls" => @calls.sort.map(&:last)}
          @response = {"model" => @model, "choices" => [{"message" => msg, "finish_reason" => c["finish_reason"]}], "usage" => @usage}
          @complete = true
        end
      when "anthropic"
        case e["type"]
        when "message_start"
          @model = e.dig("message", "model")
          @usage.merge!(e.fetch("message").fetch("usage", {}))
        when "content_block_start" then @blocks[e.fetch("index")] = e.fetch("content_block")
        when "content_block_delta"
          block = @blocks.fetch(e.fetch("index"))
          delta = e.fetch("delta")
          if delta["type"] == "text_delta"
            block["text"] << delta.fetch("text")
            @listener&.call(delta["text"])
          elsif delta["type"] == "input_json_delta"
            (block["_json"] ||= +"") << delta.fetch("partial_json")
          end
        when "content_block_stop"
          block = @blocks.fetch(e.fetch("index"))
          block["input"] = JSON.parse(block.delete("_json")) if block["_json"]
        when "message_delta"
          @reason = e.dig("delta", "stop_reason")
          @usage.merge!(e.fetch("usage", {}))
        when "message_stop"
          @response = {"model" => @model, "content" => @blocks, "usage" => @usage, "stop_reason" => @reason}
          @complete = true
        end
      end
    end
  end
end
