require "optparse"
require "shellwords"
require_relative "agent"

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
      parser.parse!(argv)
      return 0 if @help
      ENV["PATH"] = ([File.dirname(@bin)] + ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)).uniq.join(File::PATH_SEPARATOR)
      path = File.join(Session.home, "config.json")
      config = File.file?(path) ? JSON.parse(File.read(path)) : {}
      raise ArgumentError, "config.json must contain an object" unless config.is_a?(Hash)
      if @overrides["api_base"] && @overrides["api_base"] != config["api_base"]
        config.delete("api_key_env")
      end
      config = config.merge(@overrides)
      config["provider"] ||= "openai-responses"
      config["model"] ||= config["provider"] == "anthropic" ? "claude-opus-5-5" : "gpt-6.1-sol"
      case argv.shift
      when "restart"
        dir = ENV.fetch("FREE_AGENT_SESSION") { raise ArgumentError, "restart requires an active Bash session" }
        Session.open(File.basename(dir)).atomic("restart", "")
        return 0
      when "sessions"
        Session.list.each { |p| puts "#{File.basename(File.dirname(p))}\t#{JSON.parse(File.read(p)).dig('config', 'workdir')}" }
        return 0
      when "models"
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
