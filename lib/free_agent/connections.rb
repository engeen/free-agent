require "json"
require "base64"

module FreeAgent
  module Connections
    ENV_NAME = "FREE_AGENT_CONNECTIONS"
    module_function

    def entries
      JSON.parse(ENV.fetch(ENV_NAME, "{}"))
    end

    def authorization(cfg, base)
      entry = entries.fetch(cfg.fetch("connection")) { raise ArgumentError, "Unknown session connection" }
      unless entry.fetch("provider") == cfg["provider"] && entry.fetch("api_base").delete_suffix("/") == base
        raise ArgumentError, "Connection endpoint does not match the model configuration"
      end
      key = entry.fetch("api_key")
      if entry["login"]
        {"Authorization" => "Basic " + Base64.strict_encode64("#{entry['login']}:#{key}")}
      elsif cfg["provider"] == "anthropic"
        {"x-api-key" => key}
      else
        {"Authorization" => "Bearer #{key}"}
      end
    end
  end
end
