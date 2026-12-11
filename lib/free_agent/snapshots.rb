require_relative "settings"
require "find"
require "set"

module FreeAgent
  class Snapshots
    SKIP = %w[.git node_modules .venv venv __pycache__ .mypy_cache .pytest_cache .ruff_cache .tox .DS_Store].freeze

    def initialize(session)
      @session = session
      @cwd = File.realpath(session.state.fetch("config").fetch("workdir"))
      @home = File.realpath(Session.home)
      @blobs = File.join(@home, "snapshots", Digest::SHA256.hexdigest(@cwd))
    end

    def enabled?
      @cwd != File.realpath(Dir.home) && @cwd != "/" && @cwd != @home && @session.state.dig("config", "snapshots") != false
    end

    def capture
      FileUtils.mkdir_p(@blobs, mode: 0o700)
      manifest = {}
      names = []
      Find.find(@cwd) do |path|
        next if path == @cwd
        name = File.basename(path)
        Find.prune if SKIP.include?(name) || path == @home || name.end_with?(".pyc")
        next if File.directory?(path) && !File.symlink?(path)
        names << path.delete_prefix("#{@cwd}/")
      end
      # check-ignore reads the project's ignore rules without touching its index.
      ignored, _, status = Open3.capture3("git", "-c", "core.fsmonitor=false", "-C", @cwd, "check-ignore", "-z", "--stdin",
                                           stdin_data: names.join("\0") + "\0")
      names -= ignored.split("\0") if status.success?
      excluded = (@session.state["snapshot_excludes"] ||= [])
      names.each do |name|
        next if excluded.include?(name)
        path = File.join(@cwd, name)
        entry = read_entry(path)
        if entry == :large
          excluded << name
        elsif entry
          mode, data = entry
          sha = Digest::SHA256.hexdigest(data)
          Session.new(@blobs).atomic(sha, data) unless File.file?(File.join(@blobs, sha))
          manifest[name] = [mode, sha]
        end
      end
      manifest
    end

    def read_entry(path)
      st = File.lstat(path)
      return ["link", File.readlink(path)] if st.symlink?
      return unless st.file?
      return :large if st.size > 1_048_576
      [st.mode & 0o777, File.binread(path)]
    rescue Errno::ENOENT, Errno::ENOTDIR
      nil
    end

    def start
      return unless enabled?
      @session.state["pending_snapshot"] = capture
      @session.save
    end

    def finish
      return unless (before = @session.state["pending_snapshot"])
      after = capture
      changes = {}
      excluded = @session.state.fetch("snapshot_excludes")
      (before.keys | after.keys).each do |name|
        changes[name] = [before[name], after[name]] unless before[name] == after[name] || excluded.include?(name)
      end
      (@session.state["snapshots"] ||= []) << changes
      @session.state.delete("pending_snapshot")
      @session.save
    end

    def latest
      @session.state.fetch("snapshots", []).last || (raise ArgumentError, "No completed turn to undo")
    end

    def diff
      latest.each do |name, (before, after)|
        a = before ? File.join(@blobs, before.last) : File::NULL
        b = after ? File.join(@blobs, after.last) : File::NULL
        out, = Open3.capture2("diff", "-u", "-L", "a/#{name}", "-L", "b/#{name}", a, b)
        puts(out.empty? ? "mode change: #{name}" : out)
      end
    end

    def undo
      paths = latest
      # Validate the complete set before changing a file. In particular an ancestor
      # replaced by a symlink must never redirect restoration outside this workdir.
      paths.each do |name, (before, after)|
        current = @cwd
        components = name.split("/")
        raise IOError, "Invalid snapshot path" if name.start_with?("/") || components.any? { |p| p == ".." || p == "." || p.downcase == ".git" }
        components[0...-1].each do |part|
          current = File.join(current, part)
          raise IOError, "Changed parent directory: #{name}" if File.symlink?(current) || (File.exist?(current) && !File.directory?(current))
        end
        path = File.join(@cwd, name)
        raise IOError, "Changed file type: #{name}" if File.directory?(path) && !File.symlink?(path)
        entry = read_entry(path)
        actual = [entry.first, Digest::SHA256.hexdigest(entry.last)] if entry.is_a?(Array)
        raise IOError, "File changed after turn: #{name}" unless [before, after].include?(entry.nil? ? nil : actual) && entry != :large
      end
      paths.each do |name, (before, _)|
        path = File.join(@cwd, name)
        if before
          mode, sha = before
          data = File.binread(File.join(@blobs, sha))
          folder = File.dirname(path)
          FileUtils.mkdir_p(folder)
          if mode == "link"
            tmp = File.join(folder, ".free-agent-#{SecureRandom.uuid}")
            File.symlink(data, tmp)
            File.rename(tmp, path)
          else
            Tempfile.create(".free-agent", folder, binmode: true) do |f|
              f.write(data)
              f.chmod(mode)
              f.close
              File.rename(f.path, path)
            end
          end
        elsif File.symlink?(path) || File.file?(path)
          File.unlink(path)
        end
      end
      @session.state.fetch("snapshots").pop
      @session.save
      paths.size
    end
  end
end
