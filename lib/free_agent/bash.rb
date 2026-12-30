require "fileutils"
require "timeout"
require_relative "hooks"
require_relative "session_container"

module FreeAgent
  class Bash
    SCHEMA = {
      name: "bash", description: "Run bash -lc in the project directory. For detached jobs redirect output to a file.",
      parameters: {type: "object", properties: {command: {type: "string"},
        description: {type: "string", description: "Briefly describe the action in the user's language."},
        timeout_s: {type: "integer", minimum: 1, maximum: 86400}},
        required: %w[command description], additionalProperties: false}
    }.freeze

    def initialize(session)
      @session = session
    end

    def run(args, index)
      command = args.fetch("command")
      raise ArgumentError, "command must be a string" unless command.is_a?(String)
      cfg = @session.state.fetch("config")
      seconds = Integer(args.fetch("timeout_s", cfg.fetch("bash_timeout_s", 120)))
      raise ArgumentError, "timeout_s must be 1..86400" unless (1..86400).cover?(seconds)
      reason = Hooks.run(@session, "pre_bash", command: command)
      return "bash: blocked by hook: #{reason}" if reason
      dir = @session.file("outputs")
      FileUtils.mkdir_p(dir)
      path = File.join(dir, "t#{@session.state.fetch('turn')}_c#{index}.log")
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      status = nil
      killed = false
      File.open(path, "wb", 0o600) do |out|
        argv = ["bash", "-lc", command]
        env = environment(cfg)
        if cfg["docker_image"]
          argv = SessionContainer.command(@session, seconds, *argv)
          env = ENV.to_h.slice("HOME", "PATH", "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG", "TMPDIR")
        end
        pid = Process.spawn(env, *argv, in: File::NULL, out: out, err: [:child, :out],
                            chdir: cfg.fetch("workdir"), pgroup: true, unsetenv_others: true)
        begin
          Timeout.timeout(seconds + (cfg["docker_image"] ? 5 : 0)) { _, status = Process.wait2(pid) }
          killed = true if cfg["docker_image"] && [124, 137].include?(status.exitstatus)
        rescue Timeout::Error
          killed = true
        ensure
          unless status
            begin
              Process.kill("KILL", -pid)
            rescue Errno::ESRCH
            end
            Process.wait(pid) rescue nil
          end
        end
      end
      duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
      code = status && (status.exitstatus || -status.termsig)
      Hooks.run(@session, "post_bash", command: command, exit_code: code || -Signal.list.fetch("KILL"), duration_s: duration.round(3))
      @session.journal("bash", exit_code: code, timeout: killed, duration: duration, path: path)
      suffix = killed ? "[killed after #{seconds}s timeout]" : format("[exit %d, %.1fs]", code, duration)
      limit = Integer(cfg.fetch("tool_output_max_chars", 40_000))
      File.open(path, "rb") do |f|
        if limit.positive? && f.size > limit
          first = f.read(limit / 2)
          f.seek(-(limit - limit / 2), IO::SEEK_END)
          visible = cfg["docker_image"] ? File.join(@session.container_path, "outputs", File.basename(path)) : path
          marker = "\n…[full output: #{visible}]…\n".b
          output = first << marker << f.read
        else
          output = f.read
        end
        [output.force_encoding("UTF-8").scrub.chomp, suffix].reject(&:empty?).join("\n")
      end
    rescue ArgumentError, TypeError, KeyError, SystemCallError, IOError => e
      "bash: #{e.message}"
    end

    def environment(cfg)
      policy = cfg.fetch("shell_environment_policy", {})
      env = ENV.to_h.except("FA_GATEWAY_TOKEN", "FA_GATEWAY_SECRET", "FREE_AGENT_MCP", "FREE_AGENT_CONNECTIONS", "FREE_BOT_PROVIDER_KEY", "FREE_BOT_PROVIDER_LOGIN")
      case policy["inherit"]
      when "none" then env.clear
      when "core" then env.select! { |k, _| %w[HOME LANG LC_ALL LC_CTYPE LOGNAME PATH SHELL TERM TMPDIR USER TZ].include?(k) }
      end
      excludes = Array(policy["exclude"]).dup
      excludes.concat(%w[*KEY* *SECRET* *TOKEN*]) if policy["ignore_default_excludes"] == false
      matches = ->(patterns, key) { patterns.any? { |p| File.fnmatch?(p.upcase, key.upcase) } }
      env.reject! { |k, _| matches.call(excludes, k) }
      includes = Array(policy["include_only"])
      env.select! { |k, _| matches.call(includes, k) } unless includes.empty?
      env.merge(policy.fetch("set", {})).merge("FREE_AGENT_SESSION" => @session.path, "FREE_AGENT_RUBY" => RbConfig.ruby)
    end
  end
end
