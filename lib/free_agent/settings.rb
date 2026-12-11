require_relative "session"
require "open3"
require "yaml"

module FreeAgent
  module Settings
    module_function

    def read(name = "config.json")
      value = JSON.parse(File.read(File.join(Session.home, name)))
      raise ArgumentError, "#{name} must contain an object" unless value.is_a?(Hash)
      value
    rescue Errno::ENOENT
      {}
    end

    def update(name = "config.json")
      FileUtils.mkdir_p(Session.home, mode: 0o700)
      File.open(File.join(Session.home, ".settings.lock"), File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        data = read(name)
        yield data
        Session.new(Session.home).atomic(name, JSON.pretty_generate(data) + "\n")
      end
    end
  end

  class Project
    attr_reader :root
    def initialize(cwd)
      @cwd = File.realpath(cwd)
      repo, status = Open3.capture2("git", "-C", @cwd, "rev-parse", "--show-toplevel", err: File::NULL)
      @root = status.success? ? File.realpath(repo.strip) : @cwd
    end

    def trusted?
      Settings.read.dig("projects", root, "trusted") == true
    end

    def trust(value)
      Settings.update { |c| (c["projects"] ||= {})[root] = {"trusted" => value} }
    end

    def skills
      dirs = [File.join(Session.home, "skills")]
      if trusted?
        [root, @cwd].uniq.each { |d| %w[.agents .freehand .free-agent].each { |prefix| dirs << File.join(d, prefix, "skills") } }
      end
      skills = {}
      dirs.each do |dir|
        Dir.glob(File.join(dir, "*", "SKILL.md")).each do |p|
          metadata, = markdown(p)
          name = metadata.fetch("name", File.basename(File.dirname(p)))
          skills[name] = [metadata["description"], p, metadata["disable-model-invocation"]]
        end
      end
      skills
    end

    def markdown(path)
      raw = File.read(path)
      m = /\A---\r?\n(.*?)\r?\n---\r?\n(.*)\z/m.match(raw)
      return [{}, raw] unless m
      meta = YAML.safe_load(m[1]) rescue nil
      [meta.is_a?(Hash) ? meta : {}, m[2]]
    end

    def context
      files = [File.join(Session.home, "AGENTS.md")]
      if trusted?
        current = @cwd
        chain = [current]
        until current == root
          current = File.dirname(current)
          chain.unshift(current)
        end
        chain.each do |d|
          file = %w[AGENTS.md CLAUDE.md].map { |n| File.join(d, n) }.find { |p| File.file?(p) }
          files << file if file
        end
      end
      sections = ["Working directory: #{@cwd}\nRepository: #{root}\nOS: #{RUBY_PLATFORM}\nDate: #{Time.now.strftime('%F')}"]
      files.select { |p| File.file?(p) }.uniq.each { |p| sections << "#{p}\n#{File.read(p)}" }
      skills.each { |n, (desc, path, disabled)| sections << "Skill #{n}: #{desc} (#{path})" unless disabled }
      servers = Settings.read.fetch("mcp_servers", {}).keys
      sections << "MCP servers: #{servers.join(', ')}. Use free-agent mcp tools NAME or free-agent mcp call NAME TOOL JSON." unless servers.empty?
      sections.join("\n\n")
    end

    def expand(text)
      return text unless text.start_with?("/")
      name, args = text.delete_prefix("/").split(/\s+/, 2)
      return text unless name && /\A[\w-]+\z/.match?(name)
      return "Review the uncommitted changes. #{args}" if name == "review"
      return "Write an AGENTS.md for this repository. #{args}" if name == "init"
      if (skill = skills[name])
        return "Use the skill in #{skill[1]}. #{args}"
      end
      dirs = [File.join(Session.home, "commands")]
      dirs.unshift(File.join(root, ".free-agent", "commands"), File.join(root, ".freehand", "commands")) if trusted?
      file = dirs.map { |d| File.join(d, "#{name}.md") }.find { |p| File.file?(p) }
      return text unless file
      _, body = markdown(file)
      body.include?("$ARGUMENTS") ? body.gsub("$ARGUMENTS") { args.to_s } : [body.strip, args].compact.join("\n")
    end
  end
end
