module FreeAgent
  module Decisions
    module_function

    def request(model, args, images)
      evidence = args.fetch("evidence", "")
      raise ArgumentError, "Expected text evidence" unless evidence.is_a?(String)
      raise ArgumentError, "Decisions accepts only image attachments" unless images.all? { |part| part["type"] == "input_image" }
      raise ArgumentError, "Supply evidence or images for the decision" if evidence.strip.empty? && images.empty?
      parts = evidence.empty? ? [] : [{"type" => "input_text", "text" => evidence}]
      {model: model, input: [{role: "user", content: parts + images}], questions: [question(args)]}
    end

    def question(args)
      result = {type: "predicate", name: "decision", instructions: args.fetch("prompt")}
      return result unless args.key?("choices") || args.key?("levels")
      raise ArgumentError, "Choose either choices or levels" if args.key?("choices") && args.key?("levels")
      scoring = args.key?("levels")
      key = scoring ? "levels" : "choices"
      options = args[key]
      unless options.is_a?(Array) && options.length >= 2 && options.uniq == options && options.all? { |s| s.is_a?(String) && !s.strip.empty? }
        raise ArgumentError, "Expected at least two distinct nonempty options"
      end
      raise ArgumentError, "Use at most ten score levels" if scoring && options.size > 10
      result.merge(type: scoring ? "score" : "choice", key => options.map { |s| {(scoring ? :label : :value) => s, description: s} })
    end
  end
end
