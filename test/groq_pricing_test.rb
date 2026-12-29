require "minitest/autorun"
require_relative "../lib/free_agent/usage"

class GroqPricingTest < Minitest::Test
  def test_standard_groq_prices_per_million_tokens
    base = "https://api.groq.com/openai/v1/"
    {
      "openai/gpt-oss-20b" => [0.17, 0.085, 0.36],
      "openai/gpt-oss-120b" => [0.33, 0.165, 0.71],
      "openai/gpt-oss-safeguard-20b" => [0.17, 0.085, 0.36],
      "qwen/qwen3.8-27b" => [0.80, 0.80, 4.00]
    }.each do |model, expected|
      cfg = {"api_base" => base, "model" => model}
      usages = [{"prompt_tokens" => 1_000_000},
        {"prompt_tokens" => 1_000_000, "prompt_tokens_details" => {"cached_tokens" => 1_000_000}},
        {"completion_tokens" => 1_000_000}]
      usages.zip(expected).each do |usage, amount|
        assert_in_delta amount, FreeAgent::Usage.calculate(cfg, usage)[:cost_usd], 1e-12
      end
      assert_nil FreeAgent::Usage.calculate(cfg.except("api_base"), usages.first)[:cost_usd]
    end
  end
end
