require "openssl"
require_relative "mcp"

module FreeAgent
  class SessionMCP
    attr_reader :schemas

    def initialize
      @schemas = []
      @tools = {}
      JSON.parse(ENV.fetch("FREE_AGENT_MCP", "{}")).each do |name, spec|
        uri = URI(spec.fetch("endpoint"))
        unless uri.is_a?(URI::HTTPS) || (uri.is_a?(URI::HTTP) && %w[127.0.0.1 localhost ::1].include?(uri.hostname))
          raise ArgumentError, "MCP requires HTTPS or loopback"
        end
        client = MCP.new("url" => uri.to_s, "timeout_s" => Integer(spec.fetch("timeout_s", 15)).clamp(1, 120), **(spec["bearer_token"] ? {"bearer" => spec["bearer_token"]} : {}))
        begin
          client.connect do
            cursor = nil
            seen = []
            loop do
              page = client.request("tools/list", cursor ? {cursor: cursor} : {})
              page.fetch("tools").each do |tool|
                remote = tool.fetch("name")
                key = "#{name}__#{remote}"
                next unless key.match?(/\A[a-zA-Z0-9_-]{1,64}\z/) && !@tools.key?(key)
                @tools[key] = [client, remote]
                @schemas << {name: key, description: [spec["description"], tool["description"]].compact.join(" "), parameters: tool.fetch("inputSchema")}
              end
              cursor = page["nextCursor"]
              break if !cursor || seen.include?(cursor)
              seen << cursor
            end
          end
        rescue IOError, SystemCallError, SocketError, Timeout::Error, JSON::ParserError, KeyError, OpenSSL::SSL::SSLError
          warn "MCP #{name} unavailable"
        end
      end
    end

    def call(key, args)
      return "Unknown tool" unless @tools.key?(key)
      client, remote = @tools.fetch(key)
      client.connect do
        result = client.request("tools/call", {name: remote, arguments: args})
        if block_given? && !result["isError"]
          result.fetch("content", []).each do |part|
            next unless part["type"] == "image" && %w[image/png image/jpeg image/webp].include?(part["mimeType"])
            data = part["data"]
            raise ArgumentError, "Invalid MCP image" unless data.is_a?(String) && data.bytesize <= 8_000_000 && data.match?(/\A[A-Za-z0-9+\/]+=*\z/)
            yield({"type" => "input_image", "image_url" => "data:#{part.fetch("mimeType")};base64,#{data}"})
            part.replace({"type" => "text", "text" => "Image supplied in the next visual observation."})
          end
        end
        JSON.generate(result.slice("content", "isError", "structuredContent"))
      end
    rescue IOError, SystemCallError, SocketError, Timeout::Error, JSON::ParserError, KeyError, OpenSSL::SSL::SSLError
      "The MCP search could not complete. Tell the user the source is unavailable."
    end
  end
end
