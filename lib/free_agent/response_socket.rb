require "socket"
require "openssl"
require "timeout"
require "set"

module FreeAgent
  class ResponseSocket
    Unavailable = Class.new(IOError)
    attr_reader :url

    def self.enabled?(cfg, uri)
      case cfg.fetch("mid_turn_steering", "auto")
      when false, "off" then false
      when true, "on" then true
      else
        uri.host == "api.openai.com" && cfg.fetch("model").split("/").last.match?(/\Agpt-(?:[6-9]|\d{2,})(?:[.-]|$)/i)
      end
    end

    def initialize(uri, inbox, timeout)
      @uri, @inbox, @timeout = uri, inbox, timeout
      @url = uri.to_s.sub(/\Ahttp/, "ws")
      @sent = Set.new
      @pending, @accepted, @consumed = [], [], []
      @output, @earlier_usage = [], []
    end

    def write(bytes)
      Timeout.timeout(@timeout) { @io.write(bytes) }
    end

    def complete(headers, body, &delta)
      begin
        require "websocket/driver"
      rescue LoadError
        raise Unavailable, "WebSocket transport requires the websocket-driver gem"
      end
      @tcp = Socket.tcp(@uri.hostname, @uri.port, connect_timeout: 15)
      @io = @tcp
      if @uri.is_a?(URI::HTTPS)
        ctx = OpenSSL::SSL::SSLContext.new
        ctx.set_params
        @io = OpenSSL::SSL::SSLSocket.new(@tcp, ctx)
        @io.hostname = @uri.hostname
        Timeout.timeout(15) { @io.connect }
      end
      @driver = WebSocket::Driver.client(self)
      headers.each { |key, value| @driver.set_header(key, value) }
      @driver.on(:error) { |e| raise(@opened ? IOError : Unavailable, e.message) }
      @driver.on(:close) { raise IOError, "Responses WebSocket closed before completion" unless @result }
      @driver.on(:open) do
        @opened = true
        send_event(body.reject { |k, _| k == :stream }.merge(type: "response.create"))
      end
      @driver.on(:message) { |e| receive(JSON.parse(e.data), &delta) }
      @driver.start
      until @result
        send_waiting if @current
        # TLS may already have decrypted bytes which are invisible to select().
        unless @io.respond_to?(:pending) && @io.pending.positive?
          ready = IO.select([@io, @inbox.reader], nil, nil, @timeout)
          raise Timeout::Error, "Responses WebSocket idle timeout" unless ready
          if ready.first.include?(@inbox.reader)
            @inbox.reader.read_nonblock(65_536, exception: false)
            next unless ready.first.include?(@io)
          end
        end
        chunk = @io.read_nonblock(65_536, exception: false)
        next if chunk == :wait_readable
        raise(@opened ? IOError : Unavailable, "Responses WebSocket closed before completion") unless chunk
        @driver.parse(chunk)
      end
      @inbox.acknowledge(@consumed.map(&:first))
      @result.merge("output" => @output, "_earlier_usage" => @earlier_usage)
    ensure
      @io&.close
      @tcp&.close unless @tcp&.closed?
    end

    private

    def send_event(payload)
      @driver.text(JSON.generate(payload))
    end

    def send_waiting
      @inbox.entries.each do |entry|
        id, text = entry
        next unless @sent.add?(id)
        send_event(type: "response.steer", previous_response_id: @current, input: text)
        @pending << entry
      end
    end

    def receive(event)
      case event["type"]
      when "response.created"
        @current = event.fetch("response").fetch("id")
        @items = {}
        @earlier_usage << @last.fetch("usage", {}) if @last
        @last = nil
        @accepted.each do |entry|
          @output << {"type" => "message", "role" => "user", "content" => [{"type" => "input_text", "text" => entry.last}]}
          @consumed << entry
        end
        @accepted.clear
      when "response.steer.accepted"
        @accepted << @pending.shift unless @pending.empty?
      when "response.steer.failed"
        @pending.shift
      when "response.output_text.delta"
        yield event.fetch("delta") if block_given?
      when "response.output_item.done"
        @items[event.fetch("output_index", @items.size)] = event.fetch("item")
      when "response.completed", "response.incomplete"
        @last = event.fetch("response")
        @current = nil
        items = @items.empty? ? @last.fetch("output", []) : @items.sort.map(&:last)
        @output.concat(items)
        @result = @last if items.any? { |item| item["type"] == "function_call" }
      when "error", "response.failed"
        raise IOError, "Responses WebSocket error: #{event['error'] || event.dig('response', 'error')}"
      end
      @result ||= @last if @last && @pending.empty? && @accepted.empty?
    end
  end
end
