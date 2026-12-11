require_relative "session"
require_relative "provider"
require_relative "context"
require_relative "snapshots"

module FreeAgent
  class Agent
    PRICES = Usage::PRICES
    attr_reader :session
    def initialize(session, inbox: nil, &events)
      @inbox = inbox
      @session = session
      @audit = Audit.for(session)
      @events = events || ->(*) {}
    end

    def emit(type, data = {})
      @audit&.action(type, data)
      session.journal(type, data)
      @events.call(type, data)
    end

    def note(text)
      {"type" => "message", "role" => "user", "content" => [{"type" => "input_text", "text" => text}]}
    end

    def meter(state, usage, cfg = state.fetch("config"), primary: true)
      counts = Usage.calculate(cfg, usage)
      input, amount = counts.values_at(:input, :cost_usd)
      %w[input cached output].each { |key| state[key] += counts.fetch(key.to_sym) }
      state["cost"] += amount if amount
      state["context_tokens"] = input if primary
      cost = amount ? format(" | $%.4f", state["cost"]) : ""
      window = cfg["context_window"] ? "/#{cfg['context_window']}" : ""
      format("[harness] turn %d | context %d%s tokens | total in %d (cached %d) out %d%s | %.1f min elapsed",
             state["turn"], input, window, state["input"], state["cached"], state["output"], cost,
             (Time.now.to_f - state["started"]) / 60)
    end

    def instructions
      if session.state.dig("config", "docker_image")
        return "You are a coding assistant. Commands run inside the session Docker container in /workspace. " \
          "Session history is mounted read-only at #{session.container_path}. Use the provided tools as needed. " \
          "Use ask_model when you need input from another configured model."
      end
      return "Answer the supplied request using the available tools." if session.state.dig("config", "context_mode") == "programmatic"
      File.read(File.join(__dir__, "prompt.md"))
          .gsub("{transcript_path}") { session.file("transcript.json") }
          .gsub("{image_part}", "an input_image part with a data URL")
          .concat("\nTo reload the runtime, run free-agent restart through bash. The current session will continue.")
    end

    def remove_project_context(state)
      [state["items"], state["before_edit"]].compact.each do |items|
        first = items.first
        next unless first && first["role"] == "user" && first["content"].is_a?(Array)
        text = first.dig("content", 0, "text").to_s
        prefix = "Working directory: #{state.dig('config', 'workdir')}\nRepository: "
        next unless text.start_with?(prefix)
        items.shift
        # Some older Bash outputs echoed the transcript, including the injected block.
        [text, JSON.generate(text)[1...-1]].each do |copy|
          items.each do |item|
            item["output"] = item["output"].gsub(copy, "[project context omitted]") if item["type"] == "function_call_output" && item["output"].is_a?(String)
          end
        end
      end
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

    def consult_model(cfg, args, state)
      entry = cfg.fetch("model_catalog", {}).fetch(args.fetch("profile")) { raise ArgumentError, "Unknown model profile" }
      prompt = args.fetch("prompt")
      raise ArgumentError, "Expected a question" unless prompt.is_a?(String) && !prompt.strip.empty?
      return "Cost limit reached" if cfg["max_cost_usd"] && state["cost"] >= cfg["max_cost_usd"]
      provider = Provider.new(entry, audit: @audit)
      output, usage, incomplete = provider.complete([note(prompt)], "Answer the supplied question.", tools: false)
      meter(state, usage, entry, primary: false)
      text = output.flat_map { |item| Array(item["content"]) }.filter_map { |part| part["text"] }.join
      incomplete ? "#{text} [incomplete]" : text
    rescue APIError, IOError, SystemCallError, Timeout::Error
      "The selected model could not complete this request"
    end

    def run(prompt = nil, images: [])
      session.lock do
        state = session.state
        cfg = state.fetch("config")
        if ENV["FREE_BOT_MANAGED_SESSION"] == "1"
          managed = Settings.read
          cfg.merge!(managed.slice("connection", "model_catalog", "bash_enabled"))
          cfg["docker_image"] ||= managed["docker_image"] if managed["docker_image"]
        end
        provider = Provider.new(cfg, inbox: @inbox, audit: @audit)
        session.adopt_edit
        remove_project_context(state) if cfg["context_mode"] == "programmatic"
        recover(state)
        snapshots = Snapshots.new(session)
        if prompt
          snapshots.finish
          snapshots.start
          state["items"] << note(Project.new(cfg.fetch("workdir")).context) if state["items"].empty? && cfg["context_mode"] != "programmatic"
          message = note(prompt)
          message["content"].clear if prompt.empty? && images.any?
          images.each { |url| message["content"] << {"type" => "input_image", "image_url" => url} }
          state["items"] << message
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
            remove_project_context(state) if cfg["context_mode"] == "programmatic"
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
              description = args["description"]
              if call["name"] == "ask_model"
                label = cfg.dig("model_catalog", args["profile"], "label")
                description = "Консультация с моделью #{label}" if label
              end
              emit("tool_start", name: call["name"], description: description)
              result = case call["name"]
              when "bash" then cfg.fetch("bash_enabled", true) ? Bash.new(session).run(args, i + 1) : "Bash disabled"
              when "ask_model" then consult_model(cfg, args, state)
              else "Unknown tool #{call['name']}"
              end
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
