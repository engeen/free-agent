require_relative "settings"
require "timeout"

module FreeAgent
  module Services
    CLOUD = {
      "azure" => ["openai-responses", "https://%{resource}.openai.azure.com/openai/v1", "AZURE_OPENAI_API_KEY", "gpt-6.1-sol"],
      "azure-claude" => ["anthropic", "https://%{resource}.services.ai.azure.com/anthropic/v1", "ANTHROPIC_FOUNDRY_API_KEY", "claude-opus-5-5"],
      "bedrock" => ["anthropic", "https://bedrock-runtime.%{region}.amazonaws.com/anthropic/v1", "AWS_BEARER_TOKEN_BEDROCK", "global.anthropic.claude-opus-5-5"],
      "bedrock-openai" => ["openai-chat", "https://bedrock-runtime.%{region}.amazonaws.com/openai/v1", "AWS_BEARER_TOKEN_BEDROCK", "openai.gpt-oss-120b-1:0"],
      "vertex" => ["openai-chat", "https://aiplatform.googleapis.com/v1/projects/%{project}/locations/%{location}/endpoints/openapi", nil, "google/gemini-4-neon"],
      "vertex-claude" => ["anthropic", "https://aiplatform.googleapis.com/v1/projects/%{project}/locations/%{location}", nil, "claude-opus-5-5"]
    }.freeze
    module_function

    def resolve(config)
      name = config.fetch("provider")
      spec = CLOUD[name]
      return config unless spec
      raise ArgumentError, "#{name} uses its service endpoint; select the API protocol for custom endpoints" if config["api_base"]
      fields = {resource: config["resource"] || ENV["AZURE_RESOURCE_NAME"],
                project: config["project"] || ENV["GOOGLE_CLOUD_PROJECT"],
                location: config["location"] || ENV.fetch("GOOGLE_CLOUD_LOCATION", "global"),
                region: config["region"] || ENV.fetch("AWS_REGION", "us-east-1")}
      spec[1].scan(/%\{(\w+)\}/).flatten.each do |k|
        raise ArgumentError, "Set a valid #{k} for #{name}" unless /\A[a-z0-9][a-z0-9-]*\z/.match?(fields[k.to_sym].to_s)
      end
      config.merge("provider" => spec[0], "service" => name, "api_base" => format(spec[1], fields),
                   "api_key_env" => config["api_key_env"] || spec[2], "model" => config["model"] || spec[3])
    end

    def google_token
      require "googleauth"
      Google::Auth.get_application_default(["https://www.googleapis.com/auth/cloud-platform"]).fetch_access_token!.fetch("access_token")
    rescue LoadError
      raise ArgumentError, "Install the googleauth gem and configure Google Application Default Credentials"
    end

    def copilot(operation, fields = {})
      python = ENV.fetch("FREE_AGENT_COPILOT_PYTHON", "python3")
      bridge = File.expand_path("../../adapters/copilot_sdk.py", __dir__)
      FileUtils.mkdir_p(Session.home, mode: 0o700)
      input, output, wait = Open3.popen2({"FREE_AGENT_HOME" => Session.home}, python, bridge, pgroup: true)
      begin
        Timeout.timeout(600) do
          input.puts JSON.generate(fields.merge(operation: operation))
          input.close
          output.each_line do |line|
            msg = JSON.parse(line)
            raise IOError, msg["error"] if msg["error"]
            return msg["result"] if msg.key?("result")
            yield msg if block_given?
          end
          raise IOError, "Copilot SDK closed before finishing the operation"
        end
      ensure
        input.close unless input.closed?
        output.close
        unless wait.join(0.5)
          Process.kill("KILL", -wait.pid) rescue nil
          wait.join
        end
      end
    end
  end
end
