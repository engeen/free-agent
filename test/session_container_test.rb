require "minitest/autorun"
require "tmpdir"
require_relative "../lib/free_agent/bash"

class SessionContainerTest < Minitest::Test
  def test_resume_and_nested_forks_use_the_same_docker_workspace
    original = ENV["FREE_AGENT_HOME"]
    image = ENV["FREE_AGENT_TEST_DOCKER_IMAGE"]
    skip "Set FREE_AGENT_TEST_DOCKER_IMAGE for the Docker integration" unless image
    Dir.mktmpdir("container-test-", Dir.pwd) do |dir|
      ENV["FREE_AGENT_HOME"] = File.join(dir, "agent")
      work = File.join(dir, "work")
      Dir.mkdir(work)
      parent = FreeAgent::Session.create("docker_image" => image, "workdir" => work)
      box = FreeAgent::SessionContainer.new(parent.path, image)
      begin
        run = ->(session, command) { FreeAgent::Bash.new(session).run({"command" => command}, 1) }
        assert_match(/exit 0/, run.call(parent, "echo session > linked && echo layer > /tmp/marker"))
        assert_equal "session\n", File.read(File.join(work, "linked"))
        assert system("docker", "stop", "-t", "1", box.name, out: File::NULL)
        reopened = FreeAgent::Session.open(File.basename(parent.path))
        assert_match(/layer/, run.call(reopened, "cat /tmp/marker"))
        parent_hostname = run.call(reopened, "hostname").lines.first
        branch = reopened.branch.branch
        child = FreeAgent::Session.open(File.basename(branch.path))
        assert_equal File.realpath(parent.path), File.realpath(child.sandbox_root)
        assert_equal parent_hostname, run.call(child, "hostname").lines.first
        assert_match(/exit 0/, run.call(child, 'test -f "$FREE_AGENT_SESSION/state.json" && test ! -w "$FREE_AGENT_SESSION/state.json" && test -z "$FREE_AGENT_CONNECTIONS"'))
      ensure
        system("docker", "rm", "-f", box.name, out: File::NULL, err: File::NULL)
      end
    end
  ensure
    ENV["FREE_AGENT_HOME"] = original
  end
end
