require "minitest/autorun"
require_relative "../lib/free_agent/snapshots"

class SnapshotsTest < Minitest::Test
  def test_undo_with_later_edits_and_symlinks
    old = ENV["FREE_AGENT_HOME"]
    Dir.mktmpdir do |dir|
      ENV["FREE_AGENT_HOME"] = File.join(dir, "settings")
      f = File.join(dir, "data")
      File.write(f, "initial")
      File.symlink("data", File.join(dir, "link"))
      s = FreeAgent::Session.create("workdir" => dir)
      snapshot = FreeAgent::Snapshots.new(s)
      snapshot.start
      File.write(f, "updated")
      File.unlink(File.join(dir, "link"))
      snapshot.finish
      File.write(f, "later")
      assert_raises(IOError) { snapshot.undo }
      assert_equal "later", File.read(f)
      File.write(f, "updated")
      assert_equal 2, snapshot.undo
      assert_equal "initial", File.read(f)
      assert_equal "data", File.readlink(File.join(dir, "link"))
    end
  ensure
    ENV["FREE_AGENT_HOME"] = old
  end
end
