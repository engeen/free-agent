require_relative "settings"
require "timeout"
require_relative "session_container"

module FreeAgent
  module Hooks
    module_function

    def run(session, event, **fields)
      hooks = Settings.read["hooks"]
      return unless hooks.is_a?(Hash)
      entries = hooks[event]
      return unless entries
      cwd = session.state.fetch("config").fetch("workdir")
      payload = JSON.generate(fields.merge(event: event, session: File.basename(session.path), cwd: cwd)) + "\n"
      (entries.is_a?(Array) ? entries : [entries]).each do |item|
        spec = item.is_a?(String) ? {"command" => item} : item
        next unless spec.is_a?(Hash) && spec["command"].is_a?(String) && !spec["command"].strip.empty?
        timeout = Float(spec["timeout_s"], exception: false) || 15
        seconds = timeout.clamp(1, 120)
        argv = ["/bin/sh", "-c", spec["command"]]
        argv = SessionContainer.command(session, seconds, *argv) if session.state.dig("config", "docker_image")
        reason = execute(argv, payload, cwd, seconds)
        return reason if reason && event == "pre_bash"
      end
      nil
    end

    def execute(argv, payload, cwd, seconds)
      # A hook may launch a background notifier which inherits its output handles.
      # Regular files let us wait for the hook itself without waiting for pipe EOF.
      Tempfile.create("hook-in") do |input|
        input.write(payload)
        input.rewind
        Tempfile.create("hook-out") do |out|
          Tempfile.create("hook-err") do |err|
            pid = Process.spawn({"FREE_AGENT_MCP" => nil, "FREE_AGENT_CONNECTIONS" => nil, "FREE_BOT_PROVIDER_KEY" => nil, "FREE_BOT_PROVIDER_LOGIN" => nil}, *argv, chdir: cwd, in: input, out: out, err: err, pgroup: true)
            begin
              _, status = Timeout.timeout(seconds) { Process.wait2(pid) }
            ensure
              unless status
                Process.kill("KILL", -pid) rescue nil
                Process.wait(pid) rescue nil
              end
            end
            return if status.success?
            [err, out].each do |f|
              f.rewind
              text = (f.read(65_536) || +"").force_encoding("UTF-8").scrub.strip
              return text[0, 1000] unless text.empty?
            end
            return "hook exited with #{status}"
          end
        end
      end
    rescue Timeout::Error
      "hook timed out after #{seconds}s"
    rescue SystemCallError => e
      "hook could not run: #{e.message}"
    end
  end
end
