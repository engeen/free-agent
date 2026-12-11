module FreeAgent
  # The terminal produces messages; only the turn worker consumes them. The pipe
  # wakes a WebSocket read without sharing the socket between Ruby threads.
  class Inbox
    attr_reader :reader
    attr_accessor :ws_disabled
    def initialize
      @reader, @writer = IO.pipe
      @mutex = Mutex.new
      @entries = []
      @closed = false
      @seq = 0
    end

    def offer(text)
      @mutex.synchronize do
        return false if @closed
        @entries << [@seq += 1, text]
        @writer.write_nonblock(".", exception: false)
        true
      end
    end

    def entries
      @mutex.synchronize { @entries.dup }
    end

    def acknowledge(ids)
      @mutex.synchronize { @entries.reject! { |id, _| ids.include?(id) } }
    end

    def take
      @mutex.synchronize { @entries.shift(@entries.length).map(&:last) }
    end

    def close
      @mutex.synchronize do
        @closed = true
        @reader.close
        @writer.close
        @entries.shift(@entries.length).map(&:last)
      end
    end
  end
end
