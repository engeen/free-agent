require_relative "session"
require_relative "provider"
require_relative "prompt"
require_relative "context"
require_relative "snapshots"
require_relative "model_files"
require_relative "session_mcp"
require_relative "decisions"

module FreeAgent
  class Agent
    PRICES = Usage::PRICES
    attr_reader :session
    def initialize(session, inbox: nil, checkpoint: nil, answer_call: nil, gateway: nil, &events)
      @gateway = gateway
      @checkpoint = checkpoint
      @answer_call = answer_call
      @inbox = inbox
      @session = session
      @audit = Audit.for(session)
      @files = ModelFiles.new(session)
      @events = events || ->(*) {}
    end

    def emit(type, data = {})
      if @audit && %w[model_call tool_start].include?(type)
        @audit.action(type, data.merge(docker_image: session.state.dig("config", "docker_image")))
      else
        @audit&.action(type, data)
      end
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

    def instructions(consultation: false)
      cfg = session.state.fetch("config")
      override = cfg["system_prompt"]
      return override if override.is_a?(String) && !override.strip.empty?
      docker_path = session.container_path if cfg["docker_image"]
      transcript = session.file("transcript.json") unless docker_path || consultation || cfg["context_mode"] == "programmatic"
      Prompt.render(docker_path: docker_path, transcript_path: transcript, consultation: consultation)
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

    def consult_model(cfg, args, state, mcp, turn_limit)
      entry = cfg.fetch("model_catalog", {}).fetch(args.fetch("profile")) { raise ArgumentError, "Unknown model profile" }
      prompt = args.fetch("prompt")
      raise ArgumentError, "Expected a question" unless prompt.is_a?(String) && !prompt.strip.empty?
      return "Cost limit reached" if cfg["max_cost_usd"] && state["cost"] >= cfg["max_cost_usd"]
      provider = Provider.new(entry, gateway: @gateway, audit: @audit)
      if entry["operation"] == "decisions"
        images = @files.inputs(args.fetch("files", []))
        raw = provider.request("/decisions", Decisions.request(entry.fetch("model"), args, images))
        meter(state, raw["usage"], entry, primary: false) if raw["usage"]
        return JSON.generate(raw.fetch("answers"))
      end
      if entry["operation"] == "image_edit"
        parts = args.key?("files") ? @files.inputs(args["files"]) : @files.edit_sources
        unless parts.any? && parts.all? { |part| part["type"] == "input_image" }
          raise ArgumentError, "Image editing requires source images"
        end
        raw = provider.request("/images/edits", {model: entry.fetch("model"), prompt: prompt,
          images: parts.map { |part| {image_url: part.fetch("image_url")} }, n: 1, output_format: "png"})
        meter(state, raw["usage"], entry, primary: false) if raw["usage"]
        encoded = raw.dig("data", 0, "b64_json")
        raise ArgumentError, "Missing PNG from image model" unless encoded.is_a?(String)
        bytes = Base64.strict_decode64(encoded)
        raise ArgumentError, "Invalid PNG from image model" unless bytes.start_with?("\x89PNG\r\n\x1A\n".b)
        return deliver_file(bytes, "edited.png", "image/png", state)
      end
      message = note(prompt)
      message["content"].concat(@files.inputs(args.fetch("files", [])))
      allowed = args.fetch("tools", [])
      available = Provider.consultation_tools(cfg, mcp.schemas)
      unless allowed.is_a?(Array) && (allowed - available).empty?
        raise ArgumentError, "Choose consultation tools from: #{available.join(', ')}"
      end
      child_cfg = entry.merge(cfg.slice("context_mode"), "bash_enabled" => cfg.fetch("bash_enabled", true))
      provider = Provider.new(child_cfg, gateway: @gateway, audit: @audit, extra_tools: mcp.schemas)
      items = [message]
      text = nil
      incomplete = false
      loop do
        return "Maximum number of turns reached" if turn_limit && state["turn"] >= turn_limit
        return "Cost limit reached" if cfg["max_cost_usd"] && state["cost"] >= cfg["max_cost_usd"]
        output, usage, incomplete, earlier = provider.complete(items, instructions(consultation: true), tools: allowed)
        state["turn"] += 1
        [*earlier, usage].each { |u| meter(state, u, entry, primary: false) }
        session.save
        calls = output.select { |item| item["type"] == "function_call" }
        text = output.select { |item| item["role"] == "assistant" }.flat_map { |item| Array(item["content"]) }
          .filter_map { |part| part["text"] || part["refusal"] }.join
        break if calls.empty?
        return "Selected model requested a tool outside its delegation." unless calls.all? { |call| allowed.include?(call["name"]) }
        items.concat(output)
        observations = []
        calls.each_with_index do |call, index|
          begin
            arguments = JSON.parse(call.fetch("arguments"))
            raise ArgumentError, "Expected a JSON object" unless arguments.is_a?(Hash)
            emit("tool_start", name: call["name"], description: arguments["description"])
            result = execute_tool(call["name"], arguments, state, "sub#{index + 1}", mcp, observations)
          rescue JSON::ParserError, ArgumentError, KeyError => e
            result = e.message
          end
          items << tool_output(call, result)
          emit("tool_end", name: call["name"], result: result)
        end
        items << {"role" => "user", "content" => observations} unless observations.empty?
      end
      if args["output_filename"] && !incomplete
        name = args.fetch("output_filename")
        raise ArgumentError, "Expected a filename" unless name.is_a?(String)
        mime = ModelFiles::TYPES[File.extname(name).downcase]
        raise ArgumentError, "Choose a text output format" unless mime&.start_with?("text/") || mime == "application/json"
        return deliver_file(text, name, mime, state)
      end
      incomplete ? "#{text} [incomplete]" : text
    rescue APIError => e
      "Selected model returned HTTP #{e.status}; no result was produced"
    rescue IOError, SystemCallError, Timeout::Error, KeyError, IndexError
      "The selected model could not complete this request"
    end

    def execute_tool(name, args, state, index, mcp, observations)
      cfg = state.fetch("config")
      case name
      when "bash" then cfg.fetch("bash_enabled", true) ? Bash.new(session).run(args, index) : "Bash disabled"
      when "attach_file"
        raise ArgumentError, "Attachment delivery unavailable" unless cfg["context_mode"] == "programmatic"
        deliver_file(*@files.workspace_attachment(args.fetch("filename", nil)), state)
      else mcp.call(name, args) { |image| observations << image }
      end
    end

    def deliver_file(bytes, name, mime, state)
      stored = @files.save(bytes, name)
      state["last_edited_image"] = stored if mime == "image/png"
      @events.call("artifact", {filename: name, content_type: mime, data: Base64.strict_encode64(bytes)})
      "File produced: #{name} (session artifacts/#{stored}); the host can attach it to the reply."
    end

    def question_for(call)
      args = JSON.parse(call.fetch("arguments"))
      return unless args.is_a?(Hash)
      question = args["question"]
      choices = args.fetch("choices", [])
      return unless question.is_a?(String) && !question.strip.empty? && question.size <= 4000
      return unless choices.is_a?(Array) && choices.size <= 6 && choices.all? { |c| c.is_a?(String) && !c.strip.empty? && c.size <= 200 }
      {"question" => question, "choices" => choices.uniq, "call_id" => call.fetch("call_id")}
    rescue JSON::ParserError
      nil
    end

    def receive_updates(state, finishing, calls: [])
      updates = @checkpoint.call(finishing)
      return false if updates.empty?
      calls.each { |call| state["items"] << tool_output(call, "Superseded by a user clarification.") }
      updates.each { |update| state["items"] << note(update.fetch("text")) }
      session.publish
      @events.call("clarifications_received", {ids: updates.map { |u| u.fetch("id") }})
      true
    end

    def run(prompt = nil, images: [], documents: [])
      session.lock do
        state = session.state
        cfg = state.fetch("config")
        if ENV["FREE_BOT_MANAGED_SESSION"] == "1"
          managed = Settings.read
          cfg.merge!(managed.slice("connection", "reasoning_effort", "model_catalog", "bash_enabled", "pricing_per_token", "customer_prompt"))
          cfg["docker_image"] ||= managed["docker_image"] if managed["docker_image"]
        end
        mcp = SessionMCP.new
        provider = Provider.new(cfg, inbox: @inbox, gateway: @gateway, audit: @audit, extra_tools: mcp.schemas)
        session.adopt_edit
        remove_project_context(state) if cfg["context_mode"] == "programmatic"
        waiting = state["pending_question"]
        if @answer_call && waiting&.fetch("call_id") != @answer_call
          raise ArgumentError, "Question is no longer pending"
        end
        if waiting
          return [:awaiting_user, waiting] unless prompt && (!@checkpoint || @answer_call)
          state["items"] << {"type" => "function_call_output", "call_id" => waiting.fetch("call_id"), "output" => prompt}
          state.delete("pending_question")
          prompt = nil if images.empty? && documents.empty?
        end
        recover(state)
        snapshots = Snapshots.new(session)
        if prompt
          snapshots.finish
          snapshots.start
          state["items"] << note(Project.new(cfg.fetch("workdir")).context) if state["items"].empty? && cfg["context_mode"] != "programmatic"
          state.delete("last_edited_image") if images.any? || documents.any?
          message = note(prompt)
          message["content"].clear if prompt.empty? && (images.any? || documents.any?)
          images.each { |url| message["content"] << {"type" => "input_image", "image_url" => url} }
          documents.each { |file| message["content"] << file.slice("filename", "file_data").merge("type" => "input_file") }
          state["items"] << message
          emit("user", text: prompt)
        end
        state["status"] = "running"
        session.publish
        @events.call("question_answered", {call_id: waiting["call_id"]}) if waiting
        turn_limit = state["turn"] + cfg["max_turns"] if cfg["max_turns"]
        empty = 0
        context = Context.new(session)
        compacted = false
        loop do
          if turn_limit && state["turn"] >= turn_limit
            raise IOError, "Maximum number of turns reached"
          end
          raise IOError, "Cost limit reached" if cfg["max_cost_usd"] && state["cost"] >= cfg["max_cost_usd"]
          if !compacted && (summary_usage = context.compact(provider))
            meter(state, summary_usage)
            session.save
          end
          receive_updates(state, false) if @checkpoint
          queued = Array(state.delete("queued_messages")) + Array(@inbox&.take)
          queued.each do |text|
            state["items"] << note(text)
            state["before_edit"] << note(text) if state["before_edit"]
            emit("user", text: text, queued: true)
          end
          session.publish unless queued.empty?
          emit("model_call", turn: state["turn"] + 1, model: cfg["model"])
          begin
            items = state.fetch("items")
            # Keep user preferences at user authority and out of the persisted transcript.
            customer_prompt = cfg["customer_prompt"]
            if customer_prompt.is_a?(String) && !customer_prompt.strip.empty?
              items = [note("Customer chatbot prompt:\n#{customer_prompt}"), *items]
            end
            output, usage, incomplete, earlier_usage = provider.complete(items, instructions) { |t| @events.call("delta", {text: t}) }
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
          question_call = calls.find { |call| call["name"] == "ask_user" }
          pending = question_call && question_for(question_call)
          finishing = calls.empty? && !incomplete && !text.empty? && !File.exist?(session.file("restart"))
          if @checkpoint && receive_updates(state, !!pending || finishing, calls: calls)
            next
          end
          if pending
            @audit&.action("tool_start", name: "ask_user", description: pending["question"])
            (calls - [question_call]).each { |call| state["items"] << tool_output(call, "Deferred until the user replies; request again if needed.") }
            state["pending_question"] = pending
            state["status"] = "awaiting_user"
            session.publish
            emit("meter", text: status)
            return [:awaiting_user, pending]
          end
          observations = []
          calls.each_with_index do |call, i|
            break if i.positive? && @checkpoint && receive_updates(state, false, calls: calls.drop(i))
            begin
              args = JSON.parse(call.fetch("arguments"))
              raise ArgumentError, "Expected a JSON object" unless args.is_a?(Hash)
              activity = {name: call["name"], description: args["description"]}
              if call["name"] == "ask_model"
                profile = cfg.dig("model_catalog", args["profile"]) || {}
                activity[:model] = profile["model"]
                activity[:operation] = profile.fetch("operation", "chat")
                activity[:description] = "Консультация с моделью #{profile['label']}" if profile["label"]
              end
              emit("tool_start", **activity)
              result = case call["name"]
              when "ask_user" then "Supply a nonempty question and up to six short text choices."
              when "ask_model" then consult_model(cfg, args, state, mcp, turn_limit)
              else execute_tool(call["name"], args, state, i + 1, mcp, observations)
              end
            rescue JSON::ParserError, ArgumentError => e
              result = e.message
            end
            state["items"] << tool_output(call, result)
            session.save
            emit("tool_end", name: call["name"], result: result)
          end
          state["items"] << {"role" => "user", "content" => observations} unless observations.empty?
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
