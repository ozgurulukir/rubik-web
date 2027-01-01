# frozen_string_literal: true

require_relative "payload_sanitizer"

module Rubik
  module Web
    # Thread-safe fan-out pub/sub for a single session.
    # Each subscriber gets a bounded Thread::SizedQueue so a slow or stalled
    # SSE client never blocks the turn worker thread.
    class Broadcaster
      DEFAULT_CAPACITY = 256
      CLOSE_SENTINEL = :close

      def self.format_sse(event_name, payload = {})
        safe_event = PayloadSanitizer.scrub_text(event_name).gsub(/[\r\n]+/, "")
        json = PayloadSanitizer.json_safe(payload)
        "event: #{safe_event}\ndata: #{json}\n\n"
      end

      def self.format_comment(text)
        safe_text = text.to_s.gsub(/[\r\n]+/, " ")
        ": #{safe_text}\n\n"
      end

      def initialize(capacity: DEFAULT_CAPACITY)
        @capacity = Integer(capacity)
        raise ArgumentError, "capacity must be positive" unless @capacity.positive?

        @mutex = Mutex.new
        @subscribers = []
        @closed = false
      end

      def subscribe
        queue = Thread::SizedQueue.new(@capacity)
        @mutex.synchronize do
          if @closed
            queue.push(CLOSE_SENTINEL, true)
          else
            @subscribers << queue
          end
        end
        queue
      end

      def unsubscribe(queue)
        @mutex.synchronize { @subscribers.delete(queue) }
        nil
      end

      def publish(event)
        # Push while holding @mutex so close cannot pop a queue slot between a
        # concurrent publish and the close sentinel insertion.
        @mutex.synchronize do
          return 0 if @closed

          delivered = 0
          @subscribers.each do |queue|
            queue.push(event, true)
            delivered += 1
          rescue ThreadError
            # Queue is full; drop event for this slow subscriber.
            next
          end
          delivered
        end
      end

      def close
        @mutex.synchronize do
          return if @closed

          @closed = true
          @subscribers.each { |queue| push_close_sentinel(queue) }
          @subscribers.clear
        end
        nil
      end

      def closed?
        @mutex.synchronize { @closed }
      end

      def subscriber_count
        @mutex.synchronize { @subscribers.size }
      end

      private

      def push_close_sentinel(queue)
        queue.push(CLOSE_SENTINEL, true)
      rescue ThreadError
        # Make room for the close sentinel if the subscriber queue is full.
        # No publisher can refill the slot while @mutex is held.
        queue.pop(true)
        queue.push(CLOSE_SENTINEL, true)
      end
    end
  end
end
