# frozen_string_literal: true

require "json"

module Rubik
  module Web
    # Browser-backed implementation of the upstream human-dialog contract
    # (Rubik::UI::Dialog duck type consumed by AskQuestionTool):
    # interactive?, ask_single(question, options), ask_multi(question, options).
    # Each question blocks the calling worker thread on the ApprovalBroker
    # until the browser resolves the inline approval card over HTTP, the
    # request times out, or the broker is cancelled (turn cancel / dispose).
    # Deny, timeout, and cancellation all surface as :cancelled, matching
    # the TTY dialog's interrupt behavior.
    class WebDialog
      # Parity with the subagent questioner timeout (300s): long enough for
      # a human to read and answer, bounded so a forgotten card cannot
      # block a turn forever.
      DEFAULT_TIMEOUT = 300

      attr_reader :broker, :timeout

      def initialize(broker:, timeout: DEFAULT_TIMEOUT, disposed: nil)
        raise ArgumentError, "Cannot build WebDialog because timeout must be positive." unless timeout.to_f.positive?

        @broker = broker
        @timeout = timeout
        @disposed = disposed
      end

      def interactive?
        return false if @disposed&.call || @broker.disposed?

        true
      end

      # Returns the selected option (or free-text answer) as a String,
      # or :cancelled when the user declines, times out, or is cancelled.
      def ask_single(question, options)
        result = request(question, options)
        return :cancelled if result.nil?

        result[:answer].to_s
      end

      # Returns the selected options as an Array<String>, or :cancelled.
      # The browser card submits multi selections as a JSON array string;
      # a plain string answer (free-text fallback) wraps into one element.
      def ask_multi(question, options)
        result = request(question, options, multi: true)
        return :cancelled if result.nil?

        parse_multi_answer(result[:answer].to_s)
      end

      private

      def request(question, options, multi: false)
        details = multi ? { "multi_select" => true } : {}
        result = @broker.request(
          kind: "ask_user", title: question.to_s, details: details,
          options: Array(options).map(&:to_s), timeout: @timeout
        )
        return nil unless result[:decision] == "answer"

        result
      rescue ApprovalBroker::TimeoutError, ApprovalBroker::CancelledError
        nil
      end

      def parse_multi_answer(answer)
        stripped = answer.strip
        return [answer] unless stripped.start_with?("[")

        parsed = JSON.parse(stripped)
        return [answer] unless parsed.is_a?(Array)

        parsed.map(&:to_s)
      rescue JSON::ParserError
        [answer]
      end
    end
  end
end
