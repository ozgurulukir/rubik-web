# frozen_string_literal: true

module Rubik
  module Web
    # In-memory conversation history access for Session: seeded history
    # loading and active-turn clearing.
    module SessionHistory
      def conversation_history
        @state_mutex.synchronize { @conversation_history.map { |row| deep_dup_row(row) } }
      end

      def load_history!(messages)
        raise ArgumentError, "History messages must be an Array." unless messages.is_a?(Array)

        normalized = normalize_history_messages(messages).map { |row| deep_dup_row(row) }

        @state_mutex.synchronize do
          raise Session::DisposedError, "Cannot load history because session #{@id} is disposed." if @disposed
          raise Session::TurnInProgressError, "Cannot load history while a turn is active for session #{@id}." if @turn_active

          @conversation_history = normalized
          @conversation_history.size
        end
      end

      # Clears in-memory conversation turns during an active turn (!clear).
      # Unlike load_history!, this is safe to call while @turn_active is true.
      def clear_conversation!
        @state_mutex.synchronize do
          raise Session::DisposedError, "Cannot clear history because session #{@id} is disposed." if @disposed

          count = @conversation_history.size
          @conversation_history = []
          count
        end
      end

      private

      # Row hashes can contain nested mutable strings/arrays shared with callers
      # or upstream Loop#run. Copy them on both insertion and read so neither
      # side can mutate the other's view of the conversation window.
      def deep_dup_row(value)
        case value
        when Hash
          value.each_with_object({}) { |(key, item), copy| copy[deep_dup_row(key)] = deep_dup_row(item) }
        when Array
          value.map { |item| deep_dup_row(item) }
        when String
          value.dup
        else
          value
        end
      end
    end
  end
end
