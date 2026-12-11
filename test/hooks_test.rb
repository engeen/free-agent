require "minitest/autorun"
require_relative "../lib/free_agent/bash"

class HooksTest < Minitest::Test
  def test_order_veto_and_local_settings
    original = ENV["FREE_AGENT_HOME"]
    Dir.mktmpdir do |dir|
      ENV["FREE_AGENT_HOME"] = dir
      session = FreeAgent::Session.create("workdir" => dir, "hooks" => {"pre_bash" => "exit 99"})
      tool = FreeAgent::Bash.new(session)
      audit = File.join(dir, "audit")
      FreeAgent::Settings.update { |c| c["hooks"] = {"pre_bash" => ["cat >> audit", {"command" => "echo denied >&2; exit 2"}], "post_bash" => "cat >> audit"} }
      assert_match(/blocked by hook: denied/, tool.run({"command" => "touch ran"}, 1))
      refute File.exist?(File.join(dir, "ran"))
      FreeAgent::Settings.update { |c| c["hooks"]["pre_bash"] = []; c["hooks"]["post_bash"] = ["cat >> audit; exit 1", "cat >> audit"] }
      assert_match(/exit 3/, tool.run({"command" => "exit 3"}, 2))
      events = File.readlines(audit).map { |l| JSON.parse(l) }
      assert_equal %w[pre_bash post_bash post_bash], events.map { |e| e["event"] }
      assert_equal 3, events.last["exit_code"]
      assert_equal dir, events.first["cwd"]
    end
  ensure
    ENV["FREE_AGENT_HOME"] = original
  end
end
