require "minitest/autorun"
require "minitest/mock"
require "tmpdir"
require_relative "../lib/free_agent/agent"

class ConsultationTest < Minitest::Test
  def test_parent_selects_tools_and_only_the_selected_tools_execute
    Dir.mktmpdir do |dir|
      previous = ENV["FREE_AGENT_HOME"]
      ENV["FREE_AGENT_HOME"] = dir
      cfg = {"model_catalog" => {"helper" => {"provider" => "openai-responses", "model" => "helper"}},
        "workdir" => dir, "context_mode" => "programmatic"}
      session = FreeAgent::Session.create(cfg)
      agent = FreeAgent::Agent.new(session)
      mcp = FreeAgent::SessionMCP.new
      args = {"profile" => "helper", "prompt" => "Read the local fixture"}
      File.write(File.join(dir, "fixture"), "observed-value")
      command = {"type" => "function_call", "name" => "bash", "call_id" => "read",
        "arguments" => JSON.generate(command: "cat fixture", description: "Read fixture")}
      provider = FreeAgent::Provider.new(cfg["model_catalog"]["helper"])
      requests = []
      request = lambda do |_suffix, body, **_options|
        requests << body
        output = requests.size == 2 ? [{"type" => "message", "role" => "assistant",
          "content" => [{"type" => "output_text", "text" => "Read the fixture"}]}] : [command]
        {"output" => output, "usage" => {"input_tokens" => 10, "output_tokens" => 2}}
      end
      FreeAgent::Provider.stub(:new, provider) do
        provider.stub(:request, request) do
          assert_equal "Read the fixture", agent.consult_model(cfg, args.merge("tools" => ["bash"]), session.state, mcp, 5)
          assert_equal ["bash"], requests.first.fetch(:tools).map { |tool| tool[:name] }
          result = requests[1][:input].find { |item| item["type"] == "function_call_output" }
          assert_includes result.fetch("output"), "observed-value"
          assert_includes requests.first[:instructions], "one loop that sends this conversation"
          assert_match(/outside its delegation/, agent.consult_model(cfg, args, session.state, mcp, 5))
          refute requests.last.key?(:tools)
          assert_equal 1, Dir.children(session.file("outputs")).size
          assert_equal 30, session.state["input"]
        end
      end
    ensure
      ENV["FREE_AGENT_HOME"] = previous
    end
  end
end
