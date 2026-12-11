require "minitest/autorun"
require "json"
require "fileutils"
require "tmpdir"
require "socket"
require "timeout"
require "open3"

class CLITest < Minitest::Test
  BIN = File.expand_path("../bin/free-agent", __dir__)
  def test_bash_restart_resume_with_same_session
    Dir.mktmpdir do |dir|
      requests = []
      server = TCPServer.new("127.0.0.1", 0)
      worker = Thread.new do
        3.times do |i|
          socket = server.accept
          socket.gets
          headers = {}
          while (line = socket.gets) && line != "\r\n"
            k, v = line.split(":", 2)
            headers[k.downcase] = v.strip
          end
          requests << JSON.parse(socket.read(Integer(headers.fetch("content-length"))))
          output = if i.zero?
            [{type: "function_call", name: "bash", call_id: "c1", arguments: JSON.generate(
              command: "echo once >> count; free-agent restart", description: "Restart session")}]
          else
            [{type: "message", role: "assistant", content: [{type: "output_text", text: "done"}]}]
          end
          body = JSON.generate(output: output, usage: {input_tokens: 10, output_tokens: 2})
          socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
          socket.close
        end
      end
      begin
        vars = {"FREE_AGENT_HOME" => dir}
        url = "http://127.0.0.1:#{server.addr[1]}/v1"
        out, err, rc = Open3.capture3(vars, BIN, "--api-base", url, "--system-prompt", "Project reviewer", "--json", "-p", "start", chdir: dir)
        assert rc.success?, err
        events = out.lines.map { |l| JSON.parse(l) }
        assert_includes events.map { |e| e["type"] }, "restart", events.select { |e| e["type"] == "tool_end" }.inspect
        assert_equal 1, events.select { |e| e["type"] == "session" }.map { |e| e["id"] }.uniq.size
        assert_equal "done", events.last.fetch("text")
        out, err, rc = Open3.capture3(vars, BIN, "-c", "--system-prompt", "", "-p", "continue", chdir: dir)
        assert rc.success?, err
        assert_equal "done\n", out
        Timeout.timeout(2) { worker.value }
        assert_equal ["Project reviewer", "Project reviewer"], requests.first(2).map { |r| r.fetch("instructions") }
        assert_includes requests.last.fetch("instructions"), "To reload the runtime"
        assert_equal "once\n", File.read(File.join(dir, "count"))
        assert requests[1]["input"].any? { |i| i["type"] == "function_call_output" && i["output"].include?("[exit 0") }
        assert requests.last["input"].any? { |i| i["role"] == "assistant" }
      ensure
        worker.kill.join
        server.close
      end
    end
  end
end
