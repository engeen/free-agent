require "minitest/autorun"
require_relative "../lib/free_agent/settings"

class ProjectTest < Minitest::Test
  def test_project_instructions_require_trust_and_command_expands_literal_arguments
    orig = ENV["FREE_AGENT_HOME"]
    Dir.mktmpdir do |dir|
      ENV["FREE_AGENT_HOME"] = File.join(dir, "settings")
      File.write(File.join(dir, "AGENTS.md"), "trusted content")
      project = FreeAgent::Project.new(dir)
      refute_includes project.context, "trusted content"
      project.trust(true)
      assert_includes project.context, "trusted content"
      folder = File.join(dir, ".free-agent", "commands")
      FileUtils.mkdir_p(folder)
      File.write(File.join(folder, "fix.md"), 'Fix $ARGUMENTS')
      assert_equal 'Fix \\1', project.expand('/fix \\1')
    end
  ensure
    ENV["FREE_AGENT_HOME"] = orig
  end
end
