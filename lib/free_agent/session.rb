require "digest"
require "fileutils"
require "json"
require "securerandom"
require "tempfile"
require "time"

module FreeAgent
  class Session
    attr_reader :path, :state

    def self.home
      File.expand_path(ENV.fetch("FREE_AGENT_HOME", "~/.free-agent"))
    end

    def self.create(config)
      FileUtils.mkdir_p(File.join(home, "sessions"), mode: 0o700)
      path = File.join(home, "sessions", SecureRandom.uuid)
      Dir.mkdir(path, 0o700)
      session = new(path)
      config = config.dup
      history = config.delete("initial_chat_history") || []
      session.save(config: config, items: history, turn: 0, started: Time.now.to_f,
                   input: 0, cached: 0, output: 0, cost: 0, status: "idle")
      session
    end

    def self.open(id)
      raise ArgumentError, "Invalid session ID" unless /\A[\w-]+\z/.match?(id)
      session = new(File.join(home, "sessions", id))
      raise ArgumentError, "Unknown session #{id}" unless File.file?(session.file("state.json"))
      session.reload
      session
    end

    def self.list
      Dir.glob(File.join(home, "sessions", "*", "state.json")).sort_by { |f| -File.mtime(f).to_f }
    end

    def initialize(path)
      @path = path
    end

    def file(name)
      File.join(@path, name)
    end

    def atomic(name, text)
      Tempfile.create(".write-", @path) do |f|
        f.write(text)
        f.flush
        f.fsync
        File.rename(f.path, file(name))
      end
    end

    def lock
      File.open(file("lock"), File::RDWR | File::CREAT, 0o600) do |f|
        raise IOError, "Session busy" unless f.flock(File::LOCK_EX | File::LOCK_NB)
        reload
        finish_publish if @state["publishing"]
        yield
      end
    end

    def sandbox_root
      root_id = state["sandbox_root_session"] || File.basename(path)
      raise ArgumentError, "Invalid sandbox root" unless /\A[\w-]+\z/.match?(root_id)
      File.join(self.class.home, "sessions", root_id)
    end

    def container_path
      state["sandbox_root_session"] ? "/session/branches/#{File.basename(path)}" : "/session"
    end

    def branch
      lock do
        parent = File.dirname(path)
        target = File.join(parent, SecureRandom.uuid)
        Dir.mktmpdir(".branch-", parent) do |staging|
          # Publish the whole copy at once so sessions/-c never sees a partial fork.
          copy = File.join(staging, "session")
          Dir.mkdir(copy, 0o700)
          names = %w[state.json transcript.json journal.jsonl outputs images artifacts] + Dir.children(path).grep(/\Atranscript-.*\.json\z/)
          names.each do |name|
            src = file(name)
            FileUtils.cp_r(src, copy) if File.exist?(src) && !File.symlink?(src)
          end
          child = self.class.new(copy)
          child.reload
          child.adopt_edit
          child.state["parent_session"] = File.basename(path)
          if state.dig("config", "docker_image")
            child.state["sandbox_root_session"] = File.basename(sandbox_root)
          end
          child.state["status"] = "idle"
          child.publish
          if child.state["sandbox_root_session"]
            branches = File.join(sandbox_root, "branches")
            FileUtils.mkdir_p(branches, mode: 0o700)
            destination = File.join(branches, File.basename(target))
            File.rename(copy, destination)
            File.symlink(File.join(child.state["sandbox_root_session"], "branches", File.basename(target)), target)
          else
            File.rename(copy, target)
          end
        end
        self.class.open(File.basename(target))
      end
    end

    def reload
      @state = JSON.parse(File.read(file("state.json")))
    end

    def save(data = @state)
      atomic("state.json", JSON.generate(data))
      reload if data != @state
    end

    def journal(type, data = {})
      File.open(file("journal.jsonl"), "a", 0o600) do |f|
        f.puts JSON.generate(data.merge(type: type, time: Time.now.utc.iso8601(6)))
      end
    end

    def publish
      @state["publishing"] = true
      save
      finish_publish
    end

    def finish_publish
      data = JSON.pretty_generate(items: @state.fetch("items"))
      @state["transcript_sha"] = Digest::SHA256.hexdigest(data)
      atomic("transcript.json", data)
      @state.delete("publishing")
      save
    end

    def adopt_edit(tail = [])
      transcript = file("transcript.json")
      return unless File.file?(transcript)
      raw = File.read(transcript)
      return if Digest::SHA256.hexdigest(raw) == @state["transcript_sha"]
      items = JSON.parse(raw)
      items = items.fetch("items") if items.is_a?(Hash)
      raise ArgumentError, "expected an array of message objects" unless items.is_a?(Array) && items.all?(Hash)
      @state["before_edit"] ||= @state["items"].dup
      @state["items"] = items + tail
      journal("transcript_edit", count: items.size)
    rescue JSON::ParserError, ArgumentError, KeyError => e
      @state["items"] << {"role" => "user", "content" => "[harness] Invalid transcript: #{e.message}"}
    end
  end
end
