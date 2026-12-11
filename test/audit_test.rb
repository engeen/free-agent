require "minitest/autorun"
require "tmpdir"
require "uri"
require_relative "../lib/free_agent/audit"

class AuditTest < Minitest::Test
  def test_each_attempt_keeps_its_status_and_sanitized_content
    Dir.mktmpdir do |root|
      path = File.join(root, "audit.jsonl")
      audit = FreeAgent::Audit.new(path)
      args = [URI("https://example.test/responses?token=sensitive"), {model: "fixture"}, {}]
      assert_raises(IOError) do
        audit.request(*args) { |outcome| outcome[:status] = 503; raise IOError }
      end
      audit.request(*args) do |outcome|
        outcome[:status] = 200
        {"output" => [{"type" => "reasoning", "summary" => "private"}], "usage" => {"input_tokens" => 4}}
      end
      data = File.read(path)
      refute_includes data, "private"
      refute_includes data, "sensitive"
      first, failure, second, success = data.lines.map { |line| JSON.parse(line) }
      refute_equal first["id"], second["id"]
      assert_equal first["id"], failure["id"]
      assert_equal 503, failure["status"]
      assert_equal second["id"], success["id"]
      assert_equal 4, success.dig("usage", "input")
      assert_nil success.dig("usage", "cost_usd")
    end
  end
end
