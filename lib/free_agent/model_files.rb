require "base64"
require "securerandom"

module FreeAgent
  class ModelFiles
    TYPES = {".pdf" => "application/pdf", ".txt" => "text/plain", ".md" => "text/markdown",
             ".csv" => "text/csv", ".json" => "application/json", ".png" => "image/png",
             ".jpg" => "image/jpeg", ".jpeg" => "image/jpeg", ".webp" => "image/webp", ".gif" => "image/gif"}.freeze
    LIMIT = 20 * 1024 * 1024

    def initialize(session)
      @session = session
    end

    def inputs(refs)
      raise ArgumentError, "Expected up to five file references" unless refs.is_a?(Array) && refs.size <= 5
      refs.map do |ref|
        if ref.is_a?(String) && (m = /\Aattachment:([1-5])\z/.match(ref))
          attachments.fetch(m[1].to_i - 1) { raise ArgumentError, "Unknown attachment" }
        else
          name = safe_name(ref.to_s.delete_prefix("/workspace/"))
          mime = TYPES.fetch(File.extname(name).downcase) { raise ArgumentError, "Unsupported file extension" }
          path = File.join(@session.state.fetch("config").fetch("workdir"), name)
          bytes = read_regular(path)
          url = "data:#{mime};base64,#{Base64.strict_encode64(bytes)}"
          mime.start_with?("image/") ? {"type" => "input_image", "image_url" => url} :
            {"type" => "input_file", "filename" => name, "file_data" => url}
        end
      end
    end

    def workspace_attachment(filename)
      raise ArgumentError, "Expected a filename" unless filename.is_a?(String)
      name = safe_name(filename.delete_prefix("/workspace/"))
      mime = TYPES[File.extname(name).downcase]
      unless mime == "image/png" || mime&.start_with?("text/") || mime == "application/json"
        raise ArgumentError, "Choose PNG, CSV, JSON, Markdown or plain text"
      end
      bytes = read_regular(File.join(@session.state.fetch("config").fetch("workdir"), name))
      if mime == "image/png"
        raise ArgumentError, "Expected a PNG image" unless bytes.start_with?("\x89PNG\r\n\x1a\n".b)
      else
        text = bytes.force_encoding(Encoding::UTF_8)
        raise ArgumentError, "Expected a UTF-8 text file" unless text.valid_encoding? && !text.include?("\0")
      end
      [bytes, name, mime]
    end

    def edit_sources
      if (name = @session.state["last_edited_image"])
        bytes = read_regular(@session.file("artifacts/#{safe_name(name)}"))
        return [{"type" => "input_image", "image_url" => "data:image/png;base64,#{Base64.strict_encode64(bytes)}"}]
      end
      attachments.select { |part| part["type"] == "input_image" }
    end

    def attachments
      @session.state.fetch("items").reverse_each do |item|
        next unless item["role"] == "user" && item["content"].is_a?(Array)
        parts = item["content"].select { |p| %w[input_file input_image].include?(p["type"]) }
        return parts unless parts.empty?
      end
      []
    end

    def save(bytes, name)
      name = safe_name(name)
      raise ArgumentError, "Empty or oversized output file" unless bytes.bytesize.between?(1, LIMIT)
      dir = @session.file("artifacts")
      FileUtils.mkdir_p(dir, mode: 0o700)
      stored = "#{SecureRandom.uuid}-#{name}"
      File.open(File.join(dir, stored), File::WRONLY | File::CREAT | File::EXCL, 0o600) { |io| io.binmode; io.write(bytes) }
      stored
    end

    private

    def safe_name(name)
      raise ArgumentError, "Expected a plain filename" unless name.is_a?(String) && name.bytesize.between?(1, 180) &&
        !name.start_with?(".") && !name.match?(%r{[/\\[:cntrl:]]})
      name
    end

    def read_regular(path)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |io|
        raise ArgumentError, "Expected a regular file" unless io.stat.file? && io.stat.nlink == 1
        bytes = io.binmode.read(LIMIT + 1)
        raise ArgumentError, "Empty or oversized file" unless bytes && bytes.bytesize.between?(1, LIMIT)
        bytes
      end
    rescue SystemCallError
      raise ArgumentError, "File unavailable in the workspace"
    end
  end
end
