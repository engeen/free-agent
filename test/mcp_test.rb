require "minitest/autorun"
require_relative "../lib/free_agent/mcp"

class MCPTest < Minitest::Test
  def test_stdio_handshake_pagination_and_call
    Dir.mktmpdir do |d|
      script = File.join(d, "server.rb")
      File.write(script, <<~'SERVER')
        require "json"
        STDOUT.sync = true
        STDIN.each_line do |line|
          msg = JSON.parse(line)
          next unless msg["id"]
          result = case msg["method"]
          when "initialize" then {protocolVersion: "2025-03-26"}
          when "tools/list"
            msg["params"]["cursor"] ? {tools: [{name: "second"}]} : {tools: [{name: "first"}], nextCursor: "p"}
          when "tools/call" then {content: [{type: "text", text: msg["params"]["arguments"].fetch("message")}]}
          end
          puts JSON.generate(id: msg["id"], result: result)
        end
      SERVER
      old = ENV["FREE_AGENT_HOME"]
      ENV["FREE_AGENT_HOME"] = d
      begin
        FreeAgent::MCP.run(["add", "example", "--", RbConfig.ruby, script])
        out, = capture_io { FreeAgent::MCP.run(%w[tools example]) }
        assert_match(/first.*second/m, out)
        out, = capture_io { FreeAgent::MCP.run(["call", "example", "echo", '{"message":"hello"}']) }
        assert_equal "hello", JSON.parse(out).dig("content", 0, "text")
      ensure
        ENV["FREE_AGENT_HOME"] = old
      end
    end
  end
end
