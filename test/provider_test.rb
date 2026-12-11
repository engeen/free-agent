require "minitest/autorun"
require_relative "../lib/free_agent/provider"

class ProviderTest < Minitest::Test
  def test_cross_provider_history
    provider = FreeAgent::Provider.new({})
    call = {"type" => "function_call", "name" => "bash", "arguments" => '{"command":"pwd"}', "call_id" => "abc"}
    result = {"type" => "function_call_output", "call_id" => "abc", "output" => "/app"}
    items, = provider.decode("openai-chat", {"choices" => [{"message" => {"tool_calls" => [
      {"id" => "abc", "function" => call.slice("name", "arguments")} ]}}]})
    assert_equal [call], items
    converted = provider.anthropic(items + [result])
    assert_equal "abc", converted.first[:content].first[:id]
    assert_equal "abc", converted.last[:content].first["tool_use_id"]
    assert_equal "tool", provider.chat(items + [result]).last["role"]
  end
end
