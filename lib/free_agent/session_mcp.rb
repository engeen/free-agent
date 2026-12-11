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
        client = MCP.new("url" => uri.to_s, "bearer" => spec.fetch("bearer_token"), "timeout_s" => 15)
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
        JSON.generate(result.slice("content", "isError", "structuredContent"))
      end
    rescue IOError, SystemCallError, SocketError, Timeout::Error, JSON::ParserError, KeyError, OpenSSL::SSL::SSLError
      "The MCP search could not complete. Tell the user the source is unavailable."
    end
  end
end
