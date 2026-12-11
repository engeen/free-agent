require "minitest/autorun"
require "pty"
require "timeout"
require "socket"
require "websocket/driver"
require_relative "../lib/free_agent/session"

class SteeringTest < Minitest::Test
  BIN = File.expand_path("../bin/free-agent", __dir__)

  def answer_item(text)
    {type: "message", role: "assistant", content: [{type: "output_text", text: text}]}
  end

  def run_cli(server, dir, steering:, prompt: nil)
    cfg = {api_base: "http://127.0.0.1:#{server.addr[1]}/v1", mid_turn_steering: steering, snapshots: false,
           projects: {File.realpath(dir) => {trusted: true}},
           hooks: {on_session_start: "cat >> hook.log", post_turn: "cat >> hook.log"}}
    File.write(File.join(dir, "config.json"), JSON.generate(cfg))
    PTY.open do |input, tty|
      out, writer = IO.pipe
      args = prompt ? ["-p", prompt] : []
      pid = Process.spawn({"FREE_AGENT_HOME" => dir, "TERM" => "dumb"}, RbConfig.ruby, BIN, "--json", *args,
                          chdir: dir, in: tty, out: writer, err: writer)
      writer.close
      begin
        Timeout.timeout(12) do
          input.puts("original") unless prompt
          yield input, out
          input.puts("/quit") unless prompt
          _, rc = Process.wait2(pid)
          pid = nil
          assert rc.success?, out.read
        end
      ensure
        if pid
          Process.kill("KILL", pid) rescue nil
          Process.wait(pid) rescue nil
        end
        out.close
      end
    end
    events = File.readlines(File.join(dir, "hook.log")).map { |line| JSON.parse(line) }
    assert_equal %w[on_session_start post_turn], events.map { |e| e["event"] }
    assert_equal(prompt ? "done" : "replied", events.last["status"])
  end

  def read_event(out, name)
    while (line = out.gets)
      start = line.index("{")
      next unless start
      event = JSON.parse(line[start..]) rescue next
      return event if event["type"] == name
    end
    flunk "CLI stopped before #{name}"
  end

  def test_message_entered_during_bash_reaches_next_request
    check_bash_clarification(nil)
  end

  def test_one_shot_prompt_accepts_terminal_clarification_and_exits
    check_bash_clarification("Какие свежие новости в мире?")
  end

  def check_bash_clarification(prompt)
    Dir.mktmpdir do |dir|
      TCPServer.open("127.0.0.1", 0) do |server|
        run_cli(server, dir, steering: false, prompt: prompt) do |input, out|
          call = {type: "function_call", name: "bash", call_id: "1", arguments: JSON.generate(command: "while [ ! -f go ]; do sleep 0.05; done; echo complete", description: "Wait")}
          http_response(server, [call])
          read_event(out, "tool_start")
          input.puts("интересует FoxNews")
          read_event(out, "queued")
          File.write(File.join(dir, "go"), "")
          request = http_response(server, [answer_item("done")]).fetch("input")
          assert_equal 1, request.count { |i| i["content"].to_s.include?("интересует FoxNews") }
          assert_operator request.index { |i| i["type"] == "function_call_output" }, :<, request.index { |i| i["content"].to_s.include?("интересует FoxNews") }
          read_event(out, "result")
        end
      end
    end
  end

  def http_response(server, items)
    socket = server.accept
    headers = []
    while (line = socket.gets) && line != "\r\n"
      headers << line
    end
    len = headers.grep(/^Content-Length:/i).first.split(":").last.to_i
    request = JSON.parse(socket.read(len))
    body = JSON.generate(output: items)
    socket.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
    request
  ensure
    socket&.close
  end

  def open_ws(server)
    socket = server.accept
    driver = WebSocket::Driver.server(socket)
    driver.on(:connect) { driver.start }
    frames = []
    driver.on(:message) { |e| frames << JSON.parse(e.data) }
    driver.parse(socket.readpartial(16_384)) until frames.size == 1
    [socket, driver, frames]
  end

  def test_accepted_steer_at_tool_boundary_is_delivered_after_result
    Dir.mktmpdir do |dir|
      TCPServer.open("127.0.0.1", 0) do |server|
        run_cli(server, dir, steering: true) do |input, out|
          socket, driver, frames = open_ws(server)
          driver.text(JSON.generate(type: "response.created", response: {id: "r1"}))
          input.puts("keep changes local")
          driver.parse(socket.readpartial(16_384)) until frames.size == 2
          driver.text(JSON.generate(type: "response.steer.accepted"))
          call = {type: "function_call", name: "bash", call_id: "c", arguments: JSON.generate(command: "pwd", description: "Check cwd")}
          driver.text(JSON.generate(type: "response.completed", response: {output: [call]}))
          second, driver, frames = open_ws(server)
          items = frames.first.fetch("input")
          matching = items.select { |i| i["content"].to_s.include?("keep changes local") }
          assert_equal 1, matching.size
          assert_operator items.index(matching.first), :>, items.index { |i| i["type"] == "function_call_output" }
          driver.text(JSON.generate(type: "response.created", response: {id: "r2"}))
          driver.text(JSON.generate(type: "response.completed", response: {output: [answer_item("done")]}))
          read_event(out, "result")
        ensure
          socket&.close
          second&.close
        end
      end
    end
  end

  def test_upgrade_refusal_preserves_message_over_http
    Dir.mktmpdir do |dir|
      TCPServer.open("127.0.0.1", 0) do |server|
        run_cli(server, dir, steering: true) do |input, out|
          socket = server.accept
          assert_match(/^GET /, socket.gets)
          while (line = socket.gets) && line != "\r\n"
            next
          end
          input.puts("after fallback")
          read_event(out, "queued")
          socket.write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
          socket.close
          http_response(server, [answer_item("first")])
          items = http_response(server, [answer_item("done")]).fetch("input")
          assert_equal 1, items.count { |i| i["content"].to_s.include?("after fallback") }
          read_event(out, "result")
        ensure
          socket&.close
        end
      end
    end
  end

  def test_websocket_continuation_consumes_message_once
    Dir.mktmpdir do |dir|
      TCPServer.open("127.0.0.1", 0) do |server|
        run_cli(server, dir, steering: true) do |input, out|
          socket, driver, frames = open_ws(server)
          assert_equal "response.create", frames.first["type"]
          driver.text(JSON.generate(type: "response.created", response: {id: "r1"}))
          input.puts("use Ruby")
          driver.parse(socket.readpartial(16_384)) until frames.size == 2
          assert_equal({"type" => "response.steer", "previous_response_id" => "r1", "input" => "use Ruby"}, frames.last)
          driver.text(JSON.generate(type: "response.steer.accepted"))
          driver.text(JSON.generate(type: "response.completed", response: {output: [answer_item("First.")], usage: {input_tokens: 10}}))
          driver.text(JSON.generate(type: "response.created", response: {id: "r2"}))
          driver.text(JSON.generate(type: "response.completed", response: {output: [answer_item("Second.")], usage: {input_tokens: 12}}))
          assert_equal "First.Second.", read_event(out, "result")["text"]
          state = JSON.parse(File.read(Dir[File.join(dir, "sessions", "*", "state.json")].fetch(0)))
          assert_equal 22, state["input"]
          assert_equal %w[assistant user assistant], state["items"].select { |i| i["type"] == "message" }[-4..-2].map { |i| i["role"] }
        ensure
          socket&.close
        end
      end
    end
  end
end
