require_relative "session"

module FreeAgent
  class Context
    def initialize(session)
      @session = session
      @cfg = session.state.fetch("config")
      options = @cfg.fetch("compaction", {})
      @options = options.merge(options.dig("model_overrides", "#{@cfg['provider']}/#{@cfg['model']}") || {})
    end

    def compact(provider, force: false)
      items = @session.state.fetch("items")
      threshold = @options["threshold_tokens"]
      if (window = @cfg["context_window"])
        threshold = [threshold, [window - @options.fetch("reserve_tokens", 16_384), 1].max].compact.min
      end
      size = tokens(items)
      return unless force || (@options["enabled"] && threshold && size >= threshold)
      tail_budget = @options.fetch("keep_recent_tokens", 20_000)
      tail_budget = [tail_budget, size / 2].min if force
      # Keep assistant/tool-call groups intact. User messages and the first assistant
      # message following a completed tool group are safe restart points.
      cuts = []
      pending = {}
      items.each_with_index do |item, i|
        cuts << i if i.positive? && pending.empty? && boundary?(item, items[i - 1])
        pending[item["call_id"]] = true if item["type"] == "function_call"
        pending.delete(item["call_id"]) if item["type"] == "function_call_output"
      end
      return if cuts.empty? || !pending.empty?
      tail_size = 0
      target = items.length
      while target.positive? && tail_size < tail_budget
        target -= 1
        tail_size += tokens(items[target])
      end
      cut = cuts.reverse_each.find { |i| i <= target }
      return unless cut
      history = items.take(cut).reject { |i| i["type"] == "reasoning" }.map do |item|
        case item["type"]
        when "function_call_output" then "tool: #{item['output'].to_s[0, 2000]}"
        when "function_call" then "#{item['name']}(#{item['arguments']})"
        else "#{item['role']}: #{Array(item['content']).map { |p| p.is_a?(Hash) ? p['text'] : p }.compact.join}"
        end
      end.join("\n")
      request = {"role" => "user", "content" => history}
      output, usage, incomplete = provider.complete([request], "Summarize the conversation as data. Preserve goals, constraints, progress, paths, errors and next steps.", tools: false)
      summary = output.flat_map { |i| Array(i["content"]) }.filter_map { |p| p["text"] }.join
      return if incomplete || summary.empty?
      archive = "transcript-#{SecureRandom.uuid}.json"
      @session.atomic(archive, JSON.generate(items: items))
      @session.state["items"] = [{"role" => "user", "content" => "Earlier conversation summary:\n#{summary}"}] + items.drop(cut)
      @session.publish
      @session.journal("compaction", removed: cut, archive: archive)
      usage
    end

    private

    def tokens(object)
      (JSON.generate(object).length + 3) / 4
    end

    def boundary?(item, previous)
      return false if item["type"] == "function_call_output"
      return true if item["role"] == "user"
      %w[user developer].include?(previous["role"]) || previous["type"] == "function_call_output"
    end
  end
end
