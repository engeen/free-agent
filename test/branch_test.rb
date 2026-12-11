require "minitest/autorun"
require "open3"
require_relative "../lib/free_agent/session"

class BranchTest < Minitest::Test
  def test_shell_and_interactive_forks_keep_independent_history_in_shared_workdir
    original = ENV["FREE_AGENT_HOME"]
    Dir.mktmpdir do |dir|
      ENV["FREE_AGENT_HOME"] = dir
      parent = FreeAgent::Session.create("workdir" => dir, "model" => "original")
      parent.state["items"] << {"role" => "user", "content" => "first"}
      parent.publish
      parent.atomic("transcript.json", '[{"role":"user","content":"edited"}]')
      parent.journal("user", text: "first")
      bin = File.expand_path("../bin/free-agent", __dir__)
      id = File.basename(parent.path)
      out, err, status = Open3.capture3(bin, "--resume", id, "--fork", "--json", "--model", "new",
                                        stdin_data: "/branch\n/quit\n")
      assert status.success?, err
      child, grandchild = out.lines.map { |l| FreeAgent::Session.open(JSON.parse(l).fetch("id")) }
      assert_equal id, child.state["parent_session"]
      assert_equal File.basename(child.path), grandchild.state["parent_session"]
      assert_equal({"workdir" => dir, "model" => "new"}, grandchild.state["config"])
      assert_equal "edited", grandchild.state["items"].first["content"]
      assert_equal "original", parent.reload.dig("config", "model")
      assert_equal "first", parent.state["items"].first["content"]
      assert_equal "user", JSON.parse(File.readlines(grandchild.file("journal.jsonl")).first)["type"]
      parent.lock { assert_raises(IOError) { parent.branch } }
    end
  ensure
    ENV["FREE_AGENT_HOME"] = original
  end
end
