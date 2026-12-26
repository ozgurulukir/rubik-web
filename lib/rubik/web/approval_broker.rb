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
      end

      def request(kind:, title:, details: {}, options: nil, timeout: DEFAULT_TIMEOUT)
        entry = build_entry(kind: kind, title: title, details: details, options: options)
        summary = entry_summary(entry)

        @mutex.synchronize { @entries[entry.id] = entry }
        emit_event("approval_requested", summary)

        wait_for_resolution(entry, timeout)
      end

      def resolve(approval_id, decision:, answer: nil)
        normalized_decision = validate_decision!(decision)
        resolution = nil

        @mutex.synchronize do
          entry = @entries[approval_id.to_s]
          raise NotFoundError, "Approval '#{approval_id}' not found." unless entry
          raise AlreadyResolvedError, "Approval '#{approval_id}' is already #{entry.status}." unless entry.status == :pending

          entry.status = :resolved
          entry.decision = normalized_decision
          entry.answer = answer
          entry.cv.broadcast
          resolution = resolution_payload(entry)
        end

        emit_event("approval_resolved", resolution)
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
        cancelled = []

        @mutex.synchronize do
          @entries.each_value do |entry|
            next unless entry.status == :pending

            entry.status = :cancelled
            entry.decision = "cancelled"
            entry.answer = nil
            entry.cv.broadcast
            cancelled << resolution_payload(entry)
          end
        end

        cancelled.each { |payload| emit_event("approval_resolved", payload) }
        cancelled.size
      end

      private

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
        timed_out_payload = nil
        result = nil

        @mutex.synchronize do
          while entry.status == :pending
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            if remaining <= 0
              entry.status = :timed_out
              entry.decision = "timeout"
              timed_out_payload = resolution_payload(entry)
              break
            end
            entry.cv.wait(@mutex, remaining)
          end

          result = resolution_payload(entry) if entry.status == :resolved
        end

        if timed_out_payload
          emit_event("approval_resolved", timed_out_payload)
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

      def entry_summary(entry)
        {
          id: entry.id,
          kind: entry.kind,
          title: entry.title,
          details: entry.details,
          options: entry.options,
          created_at: entry.created_at
        }
      end

      def resolution_payload(entry)
        {
          id: entry.id,
          decision: entry.decision,
          answer: entry.answer
        }
      end

      def emit_event(event, payload)
        @on_event&.call(event, payload)
      end
    end
  end
end
