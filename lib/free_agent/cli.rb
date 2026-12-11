require "optparse"
require "shellwords"
require_relative "agent"
require_relative "settings"
require "io/console"
require_relative "mcp"

module FreeAgent
  class CLI
    def initialize
      @overrides = {}
      @bin = File.expand_path("../../bin/free-agent", __dir__)
    end

    def parser
      OptionParser.new do |o|
        o.banner = "Usage: free-agent [options] [sessions | models | restart]"
        o.on("-p", "--prompt TEXT", "Run once; use - for stdin") { |v| @prompt = v }
        o.on("-c", "--continue", "Continue the latest session here") { @recent = true }
        o.on("--resume ID") { |v| @id = v }
        o.on("--json", "Print JSON events") { @json = true }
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
      parser.parse!(argv)
      return 0 if @help
      ENV["PATH"] = ([File.dirname(@bin)] + ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)).uniq.join(File::PATH_SEPARATOR)
      config = Settings.read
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
        if config["provider"] == "copilot"
          allow = false
          if command == "login" && $stdin.tty?
            warn "Allow the Copilot SDK to store GitHub credentials in a local file under #{Session.home}? [y/N]"
            allow = $stdin.gets.to_s.strip.downcase == "y"
          end
          puts JSON.generate(Services.copilot(command, allow_plaintext: allow) { |m| warn m["login"].values.join(" ") if m["login"] })
          return 0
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
        if config["provider"] == "copilot"
          Services.copilot("models").fetch("models").each { |m| puts m.fetch("slug") }; return 0
        end
        Provider.new(config).request("/models").fetch("data").each { |m| puts m.fetch("id") }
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
      @s = @id ? Session.open(@id) : Session.create(config.merge("workdir" => Dir.pwd))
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
        cfg.merge!(@overrides)
        @s.save
      end
      event("session", id: File.basename(@s.path))
      if @prompt || @continuing
        interactive = ENV.delete("FREE_AGENT_RESTART_INTERACTIVE") == "1"
        run_turn(@prompt == "-" ? $stdin.read : @prompt, interactive)
        return 0 unless interactive
      end
      interactive_loop
      0
    rescue ArgumentError, KeyError, IOError, JSON::ParserError, APIError, SystemCallError, SocketError, Timeout::Error => e
      warn "free-agent: #{e.message}"
      1
    rescue Interrupt
      warn "Interrupted"
      130
    end

    def event(type, data)
      if @json
        puts JSON.generate(data.merge(type: type))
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
      prompt = @project.expand(prompt) if prompt
      status, reply = Agent.new(@s) { |t, d| event(t, d) }.run(prompt)
      if status == :restart
        args = [@bin, "--resume", File.basename(@s.path), "--resume-turn"]
        args << "--json" if @json
        exec({"FREE_AGENT_RESTART_INTERACTIVE" => interactive ? "1" : "0"}, *args)
      end
      @json ? event("result", text: reply) : puts(@streamed ? "" : reply)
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
