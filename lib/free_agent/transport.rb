module FreeAgent
  module Transport
    def self.request(uri, headers, body, cfg, outcome, &listener)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.is_a?(URI::HTTPS)
      http.open_timeout = 15
      http.read_timeout = cfg.fetch("stream_idle_timeout_ms", 300_000) / 1000.0
      req = (body ? Net::HTTP::Post : Net::HTTP::Get).new(uri.request_uri, headers)
      req.body = JSON.generate(body) if body
      http.request(req) do |res|
        outcome[:status] = res.code.to_i
        if res.code == "429" && res["retry-after"]
          value = res["retry-after"]
          seconds = begin
            value.match?(/\A\d+\z/) ? value.to_i : (Time.httpdate(value) - Time.now).ceil
          rescue ArgumentError
            nil
          end
          outcome[:retry_after] = [seconds, 1].max if seconds
        end
        unless res.is_a?(Net::HTTPSuccess)
          begin
            outcome[:response] = JSON.parse(res.body.to_s)
          rescue JSON::ParserError
            outcome[:response] = res.body.to_s
          end
          raise APIError.new(res.code.to_i, res.body.to_s[0, 1000])
        end
        if res["content-type"].to_s.include?("text/event-stream")
          stream = Stream.new(cfg.fetch("provider"), &listener)
          res.read_body { |chunk| stream.feed(chunk) }
          break stream.finish
        end
        break JSON.parse(res.body)
      end
    end
  end
end
