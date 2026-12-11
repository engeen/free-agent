require "open3"
require "json"
require "digest"

module FreeAgent
  # The caller holds the session lock while allocating or restarting its container.
  class SessionContainer
    attr_reader :name

    def initialize(session_path, image)
      @path = File.realpath(session_path)
      @image = image
      raise ArgumentError, "Invalid Docker image" unless /\A[a-zA-Z0-9][a-zA-Z0-9._\/:@-]*\z/.match?(@image.to_s)
      @owner = Digest::SHA256.hexdigest(@path)
      @name = "free-agent-#{@owner[0, 32]}"
    end

    def self.command(session, seconds, *command)
      cfg = session.state.fetch("config")
      root = session.sandbox_root
      box = new(root, cfg.fetch("docker_image"))
      File.open(File.join(root, "docker.lock"), File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        box.start([[root, "/session", true], [cfg.fetch("workdir"), "/workspace", false]], "/workspace")
      end
      ["docker", "exec", "-i", "--env", "HOME=/tmp", "--env", "FREE_AGENT_SESSION=#{session.container_path}",
       box.name, "timeout", "--kill-after=1s", "#{seconds}s", *command]
    end

    def start(mounts, workdir)
      output, status = Open3.capture2e("docker", "container", "inspect", name)
      if status.success?
        current = JSON.parse(output).fetch(0)
        config = current.fetch("Config")
        raise IOError, "Docker container name is already in use" unless config.dig("Labels", "free-agent.session") == @owner
        raise IOError, "Session already uses another Docker image" unless config["Image"] == @image
        docker!("start", name) unless current.dig("State", "Running")
      elsif output.match?(/No such (?:object|container)/i)
        args = ["run", "--detach", "--name", name, "--label", "free-agent.session=#{@owner}",
                "--cap-drop=ALL", "--security-opt=no-new-privileges", "--pids-limit=256",
                "--user", "#{Process.uid}:#{Process.gid}", "--workdir", workdir]
        mounts.each do |source, destination, readonly|
          source = File.realpath(source)
          # Docker's --mount argument uses CSV, including when an argv array is used.
          mount = ["type=bind", "source=#{source}", "target=#{destination}"]
          mount << "readonly" if readonly
          args.concat(["--mount", mount.map { |field| '"' + field.gsub('"', '""') + '"' }.join(",")])
        end
        docker!(*args, "--entrypoint", "sleep", @image, "infinity")
      else
        raise IOError, "Docker unavailable: #{output.strip}"
      end
      self
    rescue Errno::ENOENT
      raise IOError, "Docker CLI unavailable"
    end

    private

    def docker!(*args)
      output, status = Open3.capture2e("docker", *args)
      raise IOError, "Docker: #{output.strip}" unless status.success?
    end
  end
end
