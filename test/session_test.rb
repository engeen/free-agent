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

  def test_truncated_shell_output_is_valid_utf8_and_log_keeps_original_bytes
    @s.state["config"]["tool_output_max_chars"] = 10
    bytes = "Новости".b + "\xff".b + "🌍мир".b
    File.binwrite(File.join(@dir, "feed"), bytes)
    result = FreeAgent::Bash.new(@s).run({"command" => "cat feed"}, 1)
    log = @s.file("outputs/t0_c1.log")
    assert_equal bytes, File.binread(log)
    assert_equal Encoding::UTF_8, result.encoding
    assert result.valid_encoding?
    assert_includes result, "Но�\n…[full output: #{log}]…\n�ир"
    assert_includes result, "[exit 0,"
  end

  def test_shell
    tool = FreeAgent::Bash.new(@s)
    result = tool.run({"command" => "echo out; echo err >&2; exit 3"}, 1)
    assert_match(/out\nerr\n\[exit 3,/, result)
    assert_match(/killed after 1s/, tool.run({"command" => "sleep 5", "timeout_s" => 1}, 2))
  end
end
