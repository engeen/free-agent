require_relative "session"
require_relative "provider"
require_relative "context"
require_relative "snapshots"

module FreeAgent
  class Agent
    PRICES = JSON.parse(File.read(File.join(__dir__, "pricing.json"))).freeze
    attr_reader :session
    def initialize(session, inbox: nil, &events)
      @inbox = inbox
      @session = session
      @events = events || ->(*) {}
    end

    def emit(type, data = {})
      session.journal(type, data)
      @events.call(type, data)
    end

    def note(text)
      {"type" => "message", "role" => "user", "content" => [{"type" => "input_text", "text" => text}]}
    end

    def meter(state, usage)
      cached = usage.dig("input_tokens_details", "cached_tokens") || usage.dig("prompt_tokens_details", "cached_tokens") || usage.fetch("cache_read_input_tokens", 0)
      input = usage["input_tokens"] || usage.fetch("prompt_tokens", 0)
      input += cached + usage.fetch("cache_creation_input_tokens", 0) if %w[anthropic azure-claude bedrock vertex-claude].include?(state.dig("config", "provider"))
      output = usage["output_tokens"] || usage.fetch("completion_tokens", 0)
      state["input"] += input
      state["cached"] += cached
      state["output"] += output
      cfg = state.fetch("config")
      rates = cfg["pricing_per_token"] || PRICES[cfg["model"]]
      if rates
        rates = rates.fetch("long", rates) if input > rates.fetch("long_above", 272_000)
        written = usage["cache_creation_input_tokens"] || usage.dig("input_tokens_details", "cache_write_tokens") || 0
        amount = [input - cached - written, 0].max * rates.fetch("input", 0) + cached * rates.fetch("cached_input", 0) +
                 written * rates.fetch("cache_write", rates.fetch("input", 0)) + output * rates.fetch("output", 0)
      else
        amount = usage["cost_usd"]
      end
      state["cost"] += amount if amount
      state["context_tokens"] = input
      cost = amount ? format(" | $%.4f", state["cost"]) : ""
      window = cfg["context_window"] ? "/#{cfg['context_window']}" : ""
      format("[harness] turn %d | context %d%s tokens | total in %d (cached %d) out %d%s | %.1f min elapsed",
             state["turn"], input, window, state["input"], state["cached"], state["output"], cost,
             (Time.now.to_f - state["started"]) / 60)
    end

    def instructions
      File.read(File.join(__dir__, "prompt.md"))
          .gsub("{transcript_path}") { session.file("transcript.json") }
          .gsub("{image_part}", "an input_image part with a data URL")
          .concat("\nTo reload the runtime, run free-agent restart through bash. The current session will continue.")
    end

    def recover(state)
      results = state["items"].filter_map { |i| i["call_id"] if i["type"] == "function_call_output" }
      state["items"].select { |i| i["type"] == "function_call" }.each do |call|
        next if results.include?(call["call_id"])
        state["items"] << tool_output(call, "[interrupted before the result was saved; outcome unknown]")
      end
    end

    def tool_output(call, text)
      {"type" => "function_call_output", "call_id" => call.fetch("call_id"), "output" => text}
    end

    def run(prompt = nil)
      session.lock do
        state = session.state
        cfg = state.fetch("config")
        provider = Provider.new(cfg, inbox: @inbox)
        session.adopt_edit
        recover(state)
        snapshots = Snapshots.new(session)
        if prompt
          snapshots.finish
          snapshots.start
          state["items"] << note(Project.new(cfg.fetch("workdir")).context) if state["items"].empty?
          state["items"] << note(prompt)
          emit("user", text: prompt)
        end
        state["status"] = "running"
        session.publish
        start = state["turn"]
        empty = 0
        context = Context.new(session)
        compacted = false
        loop do
          if cfg["max_turns"] && state["turn"] - start >= cfg["max_turns"]
            raise IOError, "Maximum number of turns reached"
          end
          raise IOError, "Cost limit reached" if cfg["max_cost_usd"] && state["cost"] >= cfg["max_cost_usd"]
          if !compacted && (summary_usage = context.compact(provider))
            meter(state, summary_usage)
            session.save
          end
          queued = Array(state.delete("queued_messages")) + Array(@inbox&.take)
          queued.each do |text|
            state["items"] << note(text)
            state["before_edit"] << note(text) if state["before_edit"]
            emit("user", text: text, queued: true)
          end
          session.publish unless queued.empty?
          emit("model_call", turn: state["turn"] + 1)
          begin
            output, usage, incomplete, earlier_usage = provider.complete(state.fetch("items"), instructions) { |t| @events.call("delta", {text: t}) }
          rescue APIError => e
            if !compacted && e.message.match?(/context_length_exceeded|context window|prompt is too long/i) && (summary_usage = context.compact(provider, force: true))
              compacted = true
              meter(state, summary_usage)
              session.save
              next
            end
            raise unless [400, 422].include?(e.status) && state["before_edit"]
            state["items"] = state.delete("before_edit")
            state["items"] << note("[harness] Provider rejected the transcript edit. Previous context restored.")
            recover(state)
            session.publish
            next
          end
          compacted = false
          state.delete("before_edit")
          state["turn"] += 1
          Array(earlier_usage).each { |u| meter(state, u) }
          output.select { |i| i["role"] == "user" }.each do |i|
            emit("user", text: i["content"].first["text"], steered: true)
          end
          status = meter(state, usage)
          calls = output.select { |i| i["type"] == "function_call" }
          text = output.select { |i| i["type"] == "message" && i["role"] == "assistant" }.flat_map { |i| Array(i["content"]) }
                       .map { |p| p["text"] || p["refusal"] }.compact.join
          emit("assistant", text: text) unless text.empty?
          empty = output.empty? || (calls.empty? && text.empty? && !incomplete) ? empty + 1 : 0
          raise IOError, "Model returned three empty replies" if empty >= 3
          first = state["items"].length
          state["items"].concat(output)
          session.save
          calls.each_with_index do |call, i|
            begin
              args = JSON.parse(call.fetch("arguments"))
              raise ArgumentError, "Expected a JSON object" unless args.is_a?(Hash)
              emit("tool_start", name: call["name"], description: args["description"])
              result = call["name"] == "bash" ? Bash.new(session).run(args, i + 1) : "Unknown tool #{call['name']}"
            rescue JSON::ParserError, ArgumentError => e
              result = e.message
            end
            state["items"] << tool_output(call, result)
            session.save
            emit("tool_end", result: result)
          end
          session.adopt_edit(state["items"].drop(first))
          state["items"] << note(status) if cfg.fetch("status_line", true)
          emit("meter", text: status)
          restart = File.exist?(session.file("restart"))
          done = calls.empty? && !incomplete && !text.empty? && !restart
          done = false if done && @inbox && !@inbox.entries.empty?
          state["status"] = done ? "idle" : "running"
          session.publish
          if restart
            File.unlink(session.file("restart"))
            emit("restart")
            return [:restart, nil]
          end
          if done
            snapshots.finish
            return [:done, text]
          end
        end
      end
    end
  end
end
