require "optparse"
require "shellwords"
require_relative "agent"
require_relative "settings"
require "io/console"
require_relative "mcp"
require_relative "inbox"

module FreeAgent
  class CLI
    def initialize
      @overrides = {}
      @bin = File.expand_path("../../bin/free-agent", __dir__)
    end

    def parser
      OptionParser.new do |o|
        o.banner = "Usage: free-agent [options] [sessions | models | restart]"
        o.on("-p", "--prompt TEXT", "Run once; enter clarifications on a terminal, or use - for stdin") { |v| @prompt = v }
        o.on("-c", "--continue", "Continue the latest session here") { @recent = true }
        o.on("--fork", "--fork-session", "Continue in a copy of the selected session") { @fork = true }
        o.on("--resume ID") { |v| @id = v }
        o.on("--control-stdio", "JSON-line prompt and clarification checkpoints on stdin (with --json)") { @control = true }
        o.on("--answer-call ID", "Answer a pending ask_user call in the resumed session") { |id| @answer_call = id }
        o.on("--prompt-json", "Read text and image data URLs from JSON on stdin with -p -") { @prompt_json = true }
        o.on("--json", "Print JSON events") { @json = true }
        o.on("--context-mode MODE", %w[project programmatic], "Initial context: project or programmatic") { |v| @overrides["context_mode"] = v }
        o.on("--docker-image IMAGE", "Run Bash in a persistent Docker sandbox") { |v| @overrides["docker_image"] = v }
        o.on("--system-prompt TEXT", "Override the main system prompt; empty restores the default") { |v| @overrides["system_prompt"] = v }
        o.on("--gateway[=URL]", "Use a local or remote fa-gateway") { |url| @gateway_url = url || true }
        o.on("--model ID") { |v| @overrides["model"] = v }
        o.on("--provider NAME") { |v| @overrides["provider"] = v }
        o.on("--api-base URL") { |v| @overrides["api_base"] = v }
        o.on("--api-key-env VAR") { |v| @overrides["api_key_env"] = v }
        o.on("--effort LEVEL") { |v| @overrides["reasoning_effort"] = v }
        o.on("--resume-turn", "Continue an interrupted model turn") { @continuing = true }
        o.on("-h", "--help") { puts o; @help = true }
      end
    end

    def run(argv)
      $stdout.sync = true
      return MCP.run(argv.drop(1)) if argv.first == "mcp"
      if (index = argv.index("--gateway")) && argv[index + 1].to_s.start_with?("http://", "https://")
        argv[index, 2] = ["--gateway=#{argv[index + 1]}"]
      end
      parser.parse!(argv)
      return 0 if @help
      raise ArgumentError, "Use --control-stdio with --json and -p - or --resume-turn" if @control && !(@json && (@prompt == "-" || @continuing))
      raise ArgumentError, "--prompt-json requires -p -" if @prompt_json && @prompt != "-"
      ENV["PATH"] = ([File.dirname(@bin)] + ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)).uniq.join(File::PATH_SEPARATOR)
      config = Settings.read
      config.delete("hooks")
      if @gateway_url
        @overrides["gateway"] = config.fetch("gateway", {}).merge("enabled" => true)
        @overrides["gateway"]["url"] = @gateway_url if @gateway_url.is_a?(String)
      end
      if @overrides["api_base"] && @overrides["api_base"] != config["api_base"]
        config.delete("api_key_env")
      end
      if @overrides["provider"] && config["provider"] != @overrides["provider"]
        %w[model api_base api_key_env auth].each { |k| config.delete(k) }
      end
      config = config.merge(@overrides)
      config["provider"] ||= "openai-responses"
      config["model"] ||= Services::CLOUD.dig(config["provider"], 3) || (config["provider"] == "anthropic" ? "claude-opus-5-5" : "gpt-6.1-sol")
      @command = argv.shift
      case @command
      when "restart"
        dir = ENV.fetch("FREE_AGENT_SESSION") { raise ArgumentError, "restart requires an active Bash session" }
        Session.open(File.basename(dir)).atomic("restart", "")
        return 0
      when "skills"
        Project.new(Dir.pwd).skills.each { |k, (desc, file, _)| puts "#{k}  #{desc}  #{file}" }
        return 0
      when "status"
        puts JSON.pretty_generate(config.slice("model", "provider", "api_base", "api_key_env").merge("home" => Session.home))
        return 0
      when "login", "logout"
        command = @command
        if argv.first
          name = argv.shift
          config = {"provider" => (name == "openai" ? "openai-responses" : name)}
        end
        config = Services.resolve(config)
        host = config.fetch("api_base", config["provider"] == "anthropic" ? "https://api.anthropic.com/v1" : "https://api.openai.com/v1")
        key_name = [config["provider"], host.delete_suffix("/")].join(" ")
        if command == "login"
          raise ArgumentError, "Use an interactive terminal for API key entry" unless $stdin.tty?
          warn "API key for #{host}"
          key = $stdin.noecho(&:gets).to_s.strip
          warn ""
          raise ArgumentError, "Empty API key" if key.empty?
          Settings.update("auth.json") { |store| store[key_name] = key }
        else
          Settings.update("auth.json") { |store| store.delete(key_name) }
        end
        return 0
      when "sessions"
        Session.list.each { |p| puts "#{File.basename(File.dirname(p))}\t#{JSON.parse(File.read(p)).dig('config', 'workdir')}" }
        return 0
      when "models"
        Provider.new(config, gateway: gateway_for(config)).request("/models").fetch("data").each { |m| puts m.fetch("id") }
        return 0
      when nil
      else
        raise ArgumentError, parser.banner
      end
      if @recent
        path = Session.list.find { |f| JSON.parse(File.read(f)).dig("config", "workdir") == Dir.pwd }
        raise ArgumentError, "No session in this directory" unless path
        @id = File.basename(File.dirname(path))
      end
      raise ArgumentError, "--fork requires --resume ID or -c" if @fork && !@id
      @s = @id ? Session.open(@id) : Session.create(config.merge("workdir" => Dir.pwd))
      if @overrides["docker_image"] && @s.state.dig("config", "docker_image") &&
          @overrides["docker_image"] != @s.state.dig("config", "docker_image")
        raise ArgumentError, "An existing sandbox keeps its Docker image; create a new session to change it"
      end
      if @fork && @overrides["docker_image"] && !@s.state.dig("config", "docker_image")
        raise ArgumentError, "Enable Docker on the parent session before forking"
      end
      @s = @s.branch if @fork
      @project = Project.new(@s.state.fetch("config").fetch("workdir"))
      if !@id && !@prompt && $stdin.tty? && !Settings.read.fetch("projects", {}).key?(@project.root)
        warn "Load project instructions and skills from #{@project.root}? [y/N]"
        @project.trust(%w[y yes].include?($stdin.gets.to_s.strip.downcase))
      end
      @s.lock do
        cfg = @s.state.fetch("config")
        if @overrides.key?("provider") && cfg["provider"] != @overrides["provider"]
          %w[api_base api_key_env model].each { |k| cfg.delete(k) }
          cfg["model"] = config["model"]
        end
        if @overrides["api_base"] && @overrides["api_base"] != cfg["api_base"]
          cfg.delete("api_key_env")
        end
        if ENV["FREE_BOT_MANAGED_SESSION"] == "1"
          cfg["gateway"] = config["gateway"]
        end
        cfg.merge!(@overrides)
        @s.save
      end
      @gateway = gateway_for(@s.state.fetch("config"))
      announce_session
      if @prompt || @continuing
        interactive = ENV.delete("FREE_AGENT_RESTART_INTERACTIVE") == "1"
        prompt = @prompt == "-" ? (@control ? JSON.parse($stdin.readline) : $stdin.read) : @prompt
        run_turn(prompt, interactive)
        return 0 unless interactive
      end
      interactive_loop
      0
    rescue Gateway::Error => e
      event("gateway_error", code: e.code, seconds: e.seconds, quota: e.quota, text: e.message)
      1
    rescue ArgumentError, KeyError, IOError, JSON::ParserError, APIError, SystemCallError, SocketError, Timeout::Error => e
      warn "free-agent: #{e.message}"
      1
    rescue Interrupt
      warn "Interrupted"
      130
    end

    def gateway_for(config)
      options = config["gateway"]
      return unless options && options.fetch("enabled", true)
      policy = options.merge(config.slice("identity", "quota"))
      Gateway::Client.new(policy, events: method(:event)).connect!
    end

    def announce_session
      @ws_disabled = false
      Hooks.run(@s, "on_session_start")
      event("session", id: File.basename(@s.path))
    end

    def event(type, data)
      if @json
        puts JSON.generate(data.merge(type: type))
      elsif type == "gateway_waiting"
        warn "Rate limit reached. Waiting #{data.fetch('seconds')} seconds."
      elsif type == "gateway_error"
        warn data[:text]
      elsif type == "queued"
        warn "Clarification queued"
      elsif type == "delta" && @interactive_output
        @streamed = true
        print data[:text]
      elsif %w[session tool_start].include?(type)
        warn(data[:description] || data[:id] || data[:name])
      end
    end

    def run_turn(prompt, interactive)
      @interactive_output = interactive
      @streamed = false
      images = []
      documents = []
      if @prompt_json
        payload = JSON.parse(prompt)
        raise ArgumentError, "Expected a JSON object" unless payload.is_a?(Hash)
        prompt = payload.fetch("text")
        images = payload.fetch("images", [])
        documents = payload.fetch("files", [])
        unless documents.is_a?(Array) && documents.all? { |f| f.is_a?(Hash) && f["filename"].is_a?(String) &&
          f["file_data"].is_a?(String) && f["file_data"].match?(%r{\Adata:(?:application/(?:pdf|json)|text/(?:plain|csv|markdown));base64,[A-Za-z0-9+/]+=*\z}) }
          raise ArgumentError, "Expected PDF or text file data URLs"
        end
        unless prompt.is_a?(String) && images.is_a?(Array) && (images.size + documents.size).between?(1, 5) &&
            images.all? { |url| url.is_a?(String) && url.match?(%r{\Adata:image/(?:jpeg|png|webp|gif);base64,[A-Za-z0-9+/]+=*\z}) }
          raise ArgumentError, "Expected text and up to five image data URLs"
        end
      end
      prompt = @project.expand(prompt) if prompt && @s.state.dig("config", "context_mode") != "programmatic"
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      inbox = Inbox.new if $stdin.tty? && @prompt != "-"
      inbox.ws_disabled = !interactive || @ws_disabled if inbox
      checkpoint = if @control
        lambda do |finishing|
          event("input_checkpoint", closing: finishing)
          JSON.parse($stdin.readline).fetch("updates")
        end
      end
      agent = Agent.new(@s, gateway: @gateway, inbox: inbox, checkpoint: checkpoint, answer_call: @answer_call) { |t, d| event(t, d) }
      status = reply = nil
      loop do
        status, reply = inbox ? interactive_turn(agent, prompt, inbox) : agent.run(prompt, images: images, documents: documents)
        break if status == :awaiting_user || status == :restart || !inbox || inbox.entries.empty?
        # A line may arrive just as the worker finishes saving its final reply.
        prompt = nil
      end
      if status == :restart
        queued = inbox&.take
        @s.lock { @s.state["queued_messages"] = queued; @s.save } if queued && !queued.empty?
        args = [RbConfig.ruby, "-x", @bin, "--resume", File.basename(@s.path), "--resume-turn"]
        args << "--control-stdio" if @control
        args << "--json" if @json
        exec({"FREE_AGENT_RESTART_INTERACTIVE" => interactive ? "1" : "0"}, *args)
      end
      if status == :awaiting_user
        @json ? event("awaiting_user", reply) : puts([reply["question"], *reply["choices"]].join("\n"))
        return
      end
      @json ? event("result", text: reply) : puts(@streamed ? "" : reply)
    ensure
      @ws_disabled = inbox.ws_disabled if interactive && inbox
      inbox&.close
      if started && status != :restart
        outcome = if $!.is_a?(Interrupt)
          "interrupted"
        elsif $!
          "error"
        elsif status == :awaiting_user
          "awaiting_user"
        elsif interactive
          "replied"
        else
          "done"
        end
        Hooks.run(@s, "post_turn", status: outcome, elapsed_s: (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(1))
      end
    end

    def interactive_turn(agent, prompt, inbox)
      finished, signal = IO.pipe
      worker = Thread.new do
        Thread.current.report_on_exception = false
        begin
          agent.run(prompt)
        ensure
          signal.close
        end
      end
      readers = [finished, $stdin]
      loop do
        ready = IO.select(readers).first
        # Consume an already submitted line even if the worker finished in the same poll.
        break unless ready.include?($stdin)
        line = $stdin.gets
        unless line
          readers.delete($stdin)
          next
        end
        text = line.strip
        next if text.empty?
        if %r{\A/(?:quit|exit|fork|branch|undo|diff|skills|status|usage|context|model)(?:\s|$)}.match?(text)
          warn "Wait for the current turn to finish before using a slash command"
        else
          inbox.offer(text)
          event("queued", text: text)
        end
      end
      worker.value
    ensure
      if worker&.alive?
        worker.raise(Interrupt)
        begin
          worker.join
        rescue Interrupt
          # The terminal already received the interrupt.
        end
      end
      finished&.close
      signal&.close unless signal&.closed?
    end

    def interactive_loop
      require "reline"
      loop do
        line = $stdin.tty? ? Reline.readline("> ", true) : $stdin.gets
        break unless line
        line = line.strip
        next if line.empty?
        case line
        when "/quit", "/exit" then break
        when "/fork", "/branch"
          if @s.state.fetch("items").empty?
            warn "Send a message before forking"
          else
            @s = @s.branch
            announce_session
          end
        when "/undo", "/diff"
          @s.lock do
            snapshots = Snapshots.new(@s)
            line == "/diff" ? snapshots.diff : puts("Restored #{snapshots.undo} paths")
          end
        when "/skills" then @project.skills.each { |k, (desc, _, _)| puts "#{k}  #{desc}" }
        when "/status", "/usage" then @s.reload; puts JSON.pretty_generate(@s.state.slice("turn", "input", "cached", "output", "cost", "context_tokens"))
        when "/context"
          system(*Shellwords.split(ENV["VISUAL"] || ENV["EDITOR"] || "vi"), @s.file("transcript.json"))
        when %r{\A/model (.+)\z}
          model = Regexp.last_match(1)
          @s.lock { @s.state["config"]["model"] = model; @s.save }
        else
          begin
            run_turn(line, true)
          rescue Interrupt
            warn "Interrupted"
          end
        end
      end
    end
  end
end
