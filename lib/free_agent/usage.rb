require "json"

module FreeAgent
  module Usage
    PRICES = JSON.parse(File.read(File.join(__dir__, "pricing.json"))).freeze
    def self.calculate(cfg, usage)
      cached = usage.dig("input_tokens_details", "cached_tokens") || usage.dig("prompt_tokens_details", "cached_tokens") || usage.fetch("cache_read_input_tokens", 0)
      input = usage["input_tokens"] || usage.fetch("prompt_tokens", 0)
      input += cached + usage.fetch("cache_creation_input_tokens", 0) if %w[anthropic azure-claude bedrock vertex-claude].include?(cfg["provider"])
      output = usage["output_tokens"] || usage.fetch("completion_tokens", 0)
      rates = cfg["pricing_per_token"] || PRICES[cfg["model"]]
      if rates
        rates = rates.fetch("long", rates) if input > rates.fetch("long_above", 272_000)
        written = usage["cache_creation_input_tokens"] || usage.dig("input_tokens_details", "cache_write_tokens") || 0
        amount = [input - cached - written, 0].max * rates.fetch("input", 0) + cached * rates.fetch("cached_input", 0) +
                 written * rates.fetch("cache_write", rates.fetch("input", 0)) + output * rates.fetch("output", 0)
      else
        amount = usage["cost_usd"]
      end
      {input: input, cached: cached, output: output, cost_usd: amount}
    end
  end
end
