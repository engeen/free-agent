require "json"

module FreeAgent
  module Usage
    PRICES = JSON.parse(File.read(File.join(__dir__, "pricing.json"))).freeze
    # Standard Images API pricing, in USD per token. Require the modality split
    # because the same total token count can have different costs.
    def self.image_cost(rates, usage)
      details = usage["input_tokens_details"] || {}
      text, image = details.values_at("text_tokens", "image_tokens")
      output = usage["output_tokens"]
      return unless [text, image, output].all? { |n| n.is_a?(Integer) && n >= 0 }
      return unless text + image == usage["input_tokens"]

      cache = details.fetch("cached_tokens_details", {})
      cached_text = cache.fetch("text_tokens", 0)
      cached_image = cache.fetch("image_tokens", 0)
      return unless (0..text).cover?(cached_text) && (0..image).cover?(cached_image)
      return unless details.fetch("cached_tokens", cached_text + cached_image) == cached_text + cached_image

      (text - cached_text) * rates.fetch("input") + cached_text * rates.fetch("cached_input") +
        (image - cached_image) * rates.fetch("image_input") + cached_image * rates.fetch("cached_image_input") +
        output * rates.fetch("output")
    end

    def self.calculate(cfg, usage)
      cached = usage.dig("input_tokens_details", "cached_tokens") || usage.dig("prompt_tokens_details", "cached_tokens") || usage.fetch("cache_read_input_tokens", 0)
      input = usage["input_tokens"] || usage.fetch("prompt_tokens", 0)
      input += cached + usage.fetch("cache_creation_input_tokens", 0) if %w[anthropic azure-claude bedrock vertex-claude].include?(cfg["provider"])
      output = usage["output_tokens"] || usage.fetch("completion_tokens", 0)
      model = cfg["operation"] == "decisions" ? "#{cfg["model"]}/decisions" : cfg["model"]
      base = cfg["api_base"].to_s.delete_suffix("/")
      rates = cfg["pricing_per_token"] || PRICES["#{base}/#{model}"] || PRICES[model]
      if rates && rates.key?("image_input")
        amount = image_cost(rates, usage) || usage["cost_usd"]
      elsif rates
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
