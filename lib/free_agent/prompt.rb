require "erb"

module FreeAgent
  module Prompt
    TEMPLATE = ERB.new(File.read(File.join(__dir__, "prompt.md")), trim_mode: "-")

    def self.render(docker_path: nil, transcript_path: nil, consultation: false)
      TEMPLATE.result_with_hash(docker_path: docker_path, transcript_path: transcript_path, consultation: consultation).strip
    end
  end
end
