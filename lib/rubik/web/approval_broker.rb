# frozen_string_literal: true

require "securerandom"
require "time"

module Rubik
  module Web
    # Thread-safe approval & ask_user broker for non-TTY web sessions.
    # Worker threads call #request and block on a ConditionVariable until an
    # HTTP handler calls #resolve, the request times out, or #cancel_all! runs.
    class ApprovalBroker
      VALID_DECISIONS = ["approve", "deny", "answer"].freeze
      DEFAULT_TIMEOUT = 120
      MAX_RESOLVED_ENTRIES = 100
      MAX_TERMINAL_IDS = 1_000

      class NotFoundError < Rubik::Web::Error; end
      class AlreadyResolvedError < Rubik::Web::Error; end
      class TimeoutError < Rubik::Web::Error; end
      class CancelledError < Rubik::Web::Error; end

      Entry = Struct.new(
        :id, :kind, :title, :details, :options, :created_at,
        :status, :decision, :answer, :cv,
        keyword_init: true
      )

      def initialize(on_event: nil)
        @on_event = on_event
        @mutex = Mutex.new
        @entries = {}
        @terminal_order = []
        @terminal_ids = Set.new
        @event_queue = []
        @draining_events = false
        @disposed = false
      end

      def disposed?
        @mutex.synchronize { @disposed }
      end

      def request(kind:, title:, details: {}, options: nil, timeout: DEFAULT_TIMEOUT)
        raise ArgumentError, "Cannot request approval because timeout must be positive." unless timeout.to_f.positive?

        entry = build_entry(kind: kind, title: title, details: details, options: options)
        summary = entry_summary(entry)

        @mutex.synchronize do
          raise CancelledError, "Cannot request approval because broker is disposed." if @disposed

          @entries[entry.id] = entry
          queue_event("approval_requested", summary)
        end
        drain_events

        wait_for_resolution(entry, timeout)
      end

      def resolve(approval_id, decision:, answer: nil)
        normalized_decision = validate_decision!(decision)
        if normalized_decision == "answer" && answer.to_s.strip.empty?
          raise ArgumentError, "Cannot resolve with decision 'answer' because 'answer' is blank. To fix, provide a non-empty answer."
        end

        resolution = nil

        @mutex.synchronize do
          key = approval_id.to_s
          entry = @entries[key]
          unless entry
            raise AlreadyResolvedError, "Approval '#{approval_id}' is already resolved." if @terminal_ids.include?(key)

            raise NotFoundError, "Approval '#{approval_id}' not found."
          end
          raise AlreadyResolvedError, "Approval '#{approval_id}' is already #{entry.status}." unless entry.status == :pending

          entry.status = :resolved
          entry.decision = normalized_decision
          entry.answer = answer
          entry.cv.broadcast
          resolution = resolution_payload(entry)
          record_terminal_entry(entry.id)
          queue_event("approval_resolved", resolution)
        end

        drain_events
        resolution
      end

      def pending
        @mutex.synchronize do
          @entries.values
                  .select { |entry| entry.status == :pending }
                  .map { |entry| entry_summary(entry) }
        end
      end

      def cancel_all!
        drain_pending!(mark_disposed: false)
      end

      def dispose!
        drain_pending!(mark_disposed: true)
      end

      private

      def drain_pending!(mark_disposed:)
        cancelled_count = 0

        @mutex.synchronize do
          @disposed = true if mark_disposed
          @entries.each_value do |entry|
            next unless entry.status == :pending

            entry.status = :cancelled
            entry.decision = "cancelled"
            entry.answer = nil
            entry.cv.broadcast
            queue_event("approval_resolved", resolution_payload(entry))
            record_terminal_entry(entry.id)
            cancelled_count += 1
          end
        end

        drain_events
        cancelled_count
      end

      def build_entry(kind:, title:, details:, options:)
        Entry.new(
          id: SecureRandom.hex(8),
          kind: kind.to_s,
          title: title.to_s,
          details: details.is_a?(Hash) ? details : {},
          options: options.is_a?(Array) ? options.map(&:to_s) : nil,
          created_at: Time.now.utc.iso8601,
          status: :pending,
          decision: nil,
          answer: nil,
          cv: ConditionVariable.new
        )
      end

      def wait_for_resolution(entry, timeout)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout.to_f
        timed_out = false
        result = nil

        @mutex.synchronize do
          while entry.status == :pending
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            if remaining <= 0
              entry.status = :timed_out
              entry.decision = "timeout"
              queue_event("approval_resolved", resolution_payload(entry))
              record_terminal_entry(entry.id)
              timed_out = true
              break
            end
            entry.cv.wait(@mutex, remaining)
          end

          result = resolution_payload(entry) if entry.status == :resolved
        end

        if timed_out
          drain_events
          raise TimeoutError, "Approval '#{entry.id}' timed out after #{timeout}s."
        end

        raise CancelledError, "Approval '#{entry.id}' was cancelled." unless result

        result
      end

      def validate_decision!(decision)
        value = decision.to_s
        return value if VALID_DECISIONS.include?(value)

        raise ArgumentError, "Invalid decision '#{value}'. Expected one of: #{VALID_DECISIONS.join(', ')}."
      end

      # Wire-facing pending summary shared by the REST GET /approvals
      # listing, the approval_requested SSE event, and the HTML partial
      # presenter. Sanitize here (single source) so secret-shaped text
      # in title/options and sensitive keys/values in details are masked
      # identically on every path instead of relying on the SSE publish
      # hook in SessionBoot alone. HTML-looking text stays literal JSON
      # text; HTML escaping remains the partials' job via h(...).
      def entry_summary(entry)
        PayloadSanitizer.sanitize(
          {
            id: entry.id,
            kind: entry.kind,
            title: entry.title,
            details: entry.details,
            options: entry.options,
            created_at: entry.created_at
          }
        )
      end

      def resolution_payload(entry)
        {
          id: entry.id,
          decision: entry.decision,
          answer: entry.answer
        }
      end

      def record_terminal_entry(id)
        @terminal_order << id
        @entries.delete(@terminal_order.shift) while @terminal_order.size > MAX_RESOLVED_ENTRIES

        @terminal_ids.add(id)
        @terminal_ids.delete(@terminal_ids.first) while @terminal_ids.size > MAX_TERMINAL_IDS
      end

      # Enqueue under @mutex so events are ordered by the same lock that
      # transitions entry state; drain outside the lock to avoid re-entrancy
      # deadlocks when on_event calls back into the broker.
      def queue_event(event, payload)
        @event_queue << [event, payload]
      end

      def drain_events
        claimed = @mutex.synchronize do
          if @draining_events
            false
          else
            @draining_events = true
            true
          end
        end
        return unless claimed

        released = false
        loop do
          event = @mutex.synchronize do
            if @event_queue.empty?
              @draining_events = false
              released = true
              nil
            else
              @event_queue.shift
            end
          end
          break if released

          emit_event(event[0], event[1])
        end
      ensure
        @mutex.synchronize { @draining_events = false } if claimed && !released
      end

      def emit_event(event, payload)
        @on_event&.call(event, payload)
      rescue StandardError => e
        # A failing callback (e.g. a broken pub/sub sink) must never abort a
        # broker state transition, strand pending entries, or leave the rest
        # of @event_queue undelivered.
        warn_event_callback_error(event, e)
      end

      def warn_event_callback_error(event, error)
        return unless defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)

        Rubik::Log.warn(
          :web,
          "[ApprovalBroker] on_event failed for #{event}: #{error.class}: #{PayloadSanitizer.redact_error_message(error)}"
        )
      rescue StandardError
        nil
      end
    end
  end
end
