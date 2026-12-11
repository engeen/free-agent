require "minitest/autorun"
require "tmpdir"
require_relative "../lib/free_agent/session"
require_relative "../lib/free_agent/bash"

class SessionTest < Minitest::Test
  def setup
    @old = ENV["FREE_AGENT_HOME"]
    @dir = Dir.mktmpdir
    ENV["FREE_AGENT_HOME"] = @dir
    @s = FreeAgent::Session.create("workdir" => @dir)
  end

  def teardown
    ENV["FREE_AGENT_HOME"] = @old
    FileUtils.remove_entry(@dir)
  end

  def test_edit_and_lock
    @s.lock do
      assert_raises(IOError) { FreeAgent::Session.open(File.basename(@s.path)).lock {} }
      @s.publish
      @s.atomic("transcript.json", '[{"role":"user","content":"edited"}]')
      @s.adopt_edit([{"role" => "tool", "content" => "tail"}])
      assert_equal %w[edited tail], @s.state["items"].map { |m| m["content"] }
    end
  end

  def test_shell
    tool = FreeAgent::Bash.new(@s)
    result = tool.run({"command" => "echo out; echo err >&2; exit 3"}, 1)
    assert_match(/out\nerr\n\[exit 3,/, result)
    assert_match(/killed after 1s/, tool.run({"command" => "sleep 5", "timeout_s" => 1}, 2))
  end
end
