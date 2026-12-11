require_relative "session_test"
require_relative "../lib/free_agent/context"

class ContextTest < Minitest::Test
  def test_compaction_archives_complete_turns
    Dir.mktmpdir do |dir|
      s = FreeAgent::Session.new(dir)
      s.save(config: {compaction: {enabled: true, threshold_tokens: 1, keep_recent_tokens: 1}},
             items: [{role: "user", content: "first"}, {type: "function_call", call_id: "c", name: "bash"},
                     {type: "function_call_output", call_id: "c", output: "done"}, {role: "user", content: "second"}])
      fake = Object.new
      def fake.complete(_, _, tools:)
        raise if tools
        [[{"content" => [{"text" => "checkpoint"}]}], {"input_tokens" => 20}, false]
      end
      usage = FreeAgent::Context.new(s).compact(fake)
      assert_equal 20, usage["input_tokens"]
      assert_equal "second", s.state["items"].last["content"]
      assert_equal 4, JSON.parse(File.read(Dir[File.join(dir, "transcript-*.json")].fetch(0)))["items"].size
    end
  end
end
