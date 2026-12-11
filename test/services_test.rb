require "minitest/autorun"
require_relative "../lib/free_agent/services"

class ServicesTest < Minitest::Test
  def test_cloud_credentials_are_bound_to_service
    bedrock = FreeAgent::Services.resolve("provider" => "bedrock", "region" => "us-east-2")
    assert_equal "anthropic", bedrock["provider"]
    assert_equal "https://bedrock-runtime.us-east-2.amazonaws.com/anthropic/v1", bedrock["api_base"]
    assert_raises(ArgumentError) { FreeAgent::Services.resolve("provider" => "azure", "resource" => "x/y") }
    assert_raises(ArgumentError) { FreeAgent::Services.resolve("provider" => "vertex", "api_base" => "https://elsewhere.example") }
  end
end
