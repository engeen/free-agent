require_relative "settings"
require "net/http"
require "timeout"
require "uri"

module FreeAgent
  class MCP
    def self.run(argv)
      action, name, *args = argv
      servers = Settings.read.fetch("mcp_servers", {})
      case action
      when nil, "list" then puts servers.keys
      when "add"
        raise ArgumentError, "Specify a server name" unless name
        spec = {}
        env = {}
        headers = {}
        while (opt = args.shift)
          case opt
          when "--" then spec["command"] = args.shift; spec["args"] = args; break
          when "--env", "--header"
            k, v = args.shift.to_s.split("=", 2)
            raise ArgumentError, "Expected NAME=value" unless k && v
            (opt == "--env" ? env : headers)[k] = v
          when "--url" then spec["url"] = args.shift
          else raise ArgumentError, "Unknown MCP option #{opt}"
          end
        end
        raise ArgumentError, "Specify --url URL or -- COMMAND" unless [spec["url"], spec["command"]].compact.size == 1
        spec["env"] = env unless env.empty?
        spec["headers"] = headers unless headers.empty?
        Settings.update { |c| (c["mcp_servers"] ||= {})[name] = spec }
      when "remove" then Settings.update { |c| c.fetch("mcp_servers", {}).delete(name) }
      when "tools", "call"
        client = new(servers.fetch(name) { raise ArgumentError, "Unknown MCP server #{name}" })
        client.connect do
          if action == "tools"
            tools = []
            params = {}
            loop do
              page = client.request("tools/list", params)
              tools.concat(page.fetch("tools"))
              cursor = page["nextCursor"]
              break unless cursor && !cursor.empty?
              raise IOError, "Repeated MCP pagination cursor" if params[:cursor] == cursor
              params = {cursor: cursor}
            end
            args.empty? ? tools.each { |t| puts "#{t['name']}  #{t['description']}" } : puts(JSON.pretty_generate(tools.find { |t| t["name"] == args.first } || (raise ArgumentError, "Unknown tool")))
          else
            tool = args.fetch(0)
            params = JSON.parse(args.fetch(1, "{}"))
            puts JSON.pretty_generate(client.request("tools/call", {name: tool, arguments: params}))
          end
        end
      else
        raise ArgumentError, "Expected mcp list, add, remove, tools or call"
      end
      0
    end

    def initialize(spec)
      @spec = spec
      @next_id = 0
    end

    def expand(values)
      values.transform_values { |v| v.gsub(/\$\{(\w+)\}/) { ENV.fetch(Regexp.last_match(1)) } }
    end

    def connect
      @session_id = @version = nil
      if @spec["url"]
        @uri = URI(@spec.fetch("url"))
        raise ArgumentError, "Expected an HTTP URL" unless @uri.is_a?(URI::HTTP)
      else
        @input, @output, @wait = Open3.popen2(expand(@spec.fetch("env", {})), [@spec.fetch("command"), @spec.fetch("command")], *@spec.fetch("args", []), pgroup: true)
      end
      negotiated = request("initialize", {protocolVersion: "2025-03-26", capabilities: {}, clientInfo: {name: "free-agent", version: "0.1"}})
      @version = negotiated.fetch("protocolVersion")
      transmit({jsonrpc: "2.0", method: "notifications/initialized"})
      yield
    ensure
      @input&.close
      @output&.close
      if @wait && !@wait.join(0.5)
        Process.kill("KILL", -@wait.pid) rescue nil
        @wait.join
      end
    end

    def request(method, params)
      @next_id += 1
      result = Timeout.timeout(@spec.fetch("timeout_s", 60)) do
        transmit({jsonrpc: "2.0", id: @next_id, method: method, params: params})
      end
      raise IOError, "MCP: #{result['error']}" if result["error"]
      result.fetch("result")
    end

    def transmit(message)
      if @uri
        headers = expand(@spec.fetch("headers", {})).merge("Content-Type" => "application/json", "Accept" => "application/json, text/event-stream")
        headers["Authorization"] = "Bearer #{@spec.fetch('bearer')}" if @spec.key?("bearer")
        headers["Mcp-Session-Id"] = @session_id if @session_id
        headers["MCP-Protocol-Version"] = @version if @version
        res = Net::HTTP.post(@uri, JSON.generate(message), headers)
        raise IOError, "MCP HTTP #{res.code}" unless res.is_a?(Net::HTTPSuccess)
        @session_id ||= res["Mcp-Session-Id"]
        return unless message[:id]
        if res["content-type"].to_s.include?("text/event-stream")
          res.body.split(/\r?\n\r?\n/).each do |event|
            data = event.lines.grep(/\Adata:/).map { |l| l.delete_prefix("data:").strip }.join("\n")
            next if data.empty?
            value = JSON.parse(data)
            return value if value["id"] == message[:id] && !value["method"]
          end
          raise IOError, "MCP stream ended before the response"
        end
        value = JSON.parse(res.body)
        raise IOError, "Unexpected MCP response ID" unless value["id"] == message[:id]
        return value
      end
      @input.puts JSON.generate(message)
      @input.flush
      return unless message[:id]
      while (line = @output.gets)
        value = JSON.parse(line)
        if value["method"] && value["id"]
          @input.puts JSON.generate(jsonrpc: "2.0", id: value["id"], error: {code: -32601, message: "Unsupported client method"})
          @input.flush
        elsif value["id"] == message[:id]
          return value
        end
      end
      raise IOError, "MCP server closed stdout"
    end
  end
end
