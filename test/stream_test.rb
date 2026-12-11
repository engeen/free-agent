require "minitest/autorun"
require_relative "../lib/free_agent/stream"

class StreamTest < Minitest::Test
  def test_fragmented_chat_tool_and_trailing_usage
    s = FreeAgent::Stream.new("openai-chat")
    frames = [
      {choices: [{delta: {tool_calls: [{index: 0, id: "c", function: {name: "bash", arguments: '{"command":'}}]}}]},
      {choices: [{delta: {tool_calls: [{index: 0, function: {arguments: '"é"}'}}]}, finish_reason: "tool_calls"}]},
      {choices: [], usage: {prompt_tokens: 10}}
    ]
    frames.each { |f| "data: #{JSON.generate(f)}\r\n\r\n".b.each_byte { |b| s.feed(b.chr) } }
    result = s.finish
    assert_equal '{"command":"é"}', result.dig("choices", 0, "message", "tool_calls", 0, "function", "arguments")
    assert_equal 10, result.dig("usage", "prompt_tokens")
  end

  def test_unfinished_tool_never_delivered
    s = FreeAgent::Stream.new("openai-responses")
    s.feed("data: {\"type\":\"response.created\"}\n\n")
    assert_raises(IOError) { s.finish }
  end
end
