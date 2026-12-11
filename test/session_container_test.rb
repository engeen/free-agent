require "minitest/autorun"
require "tmpdir"
require_relative "../lib/free_agent/session_container"

class SessionContainerTest < Minitest::Test
  def test_reopens_same_container_and_preserves_session_mount
    image = ENV["FREE_AGENT_TEST_DOCKER_IMAGE"]
    skip "Set FREE_AGENT_TEST_DOCKER_IMAGE for the Docker integration" unless image
    Dir.mktmpdir("container-test-", Dir.pwd) do |dir|
      container = FreeAgent::SessionContainer.new(dir, image)
      mounts = [[dir, "/session", false]]
      begin
        container.start(mounts, "/session")
        assert system("docker", "exec", container.name, "sh", "-c", "echo session > linked && echo layer > /tmp/marker")
        assert_equal "session\n", File.read(File.join(dir, "linked"))
        assert system("docker", "stop", "-t", "1", container.name, out: File::NULL)
        reopened = FreeAgent::SessionContainer.new(dir, image).start(mounts, "/session")
        assert_equal container.name, reopened.name
        value, status = Open3.capture2("docker", "exec", reopened.name, "cat", "/tmp/marker")
        assert status.success?
        assert_equal "layer\n", value
      ensure
        system("docker", "rm", "-f", container.name, out: File::NULL, err: File::NULL)
      end
    end
  end
end
