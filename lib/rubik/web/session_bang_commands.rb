# frozen_string_literal: true

module Rubik
  module Web
    # Intercepts `!` commands before the agent loop runs, dispatching them
    # through rubik's UI-agnostic CommandRunner and returning a chat-turn
    # result so SSE/transcript handling stays identical to normal turns.
    module SessionBangCommands
      MIXED_BLOCK_REFUSAL = "Refusing input: it starts with a bang command but also contains " \
                            "non-command lines. Run bang commands one at a time, or send " \
                            "prompts without a leading '!'."

      private

      def bang_command_input?(prompt)
        text = prompt.to_s
        parser = Rubik::REPL::CommandParser
        parser.bang_command_block?(text) || parser.bang_mixed_block?(text) || parser.parse(text).type == :command
      end

      def execute_bang_turn(prompt)
        raise Rubik::Orchestrator::CancelledError, SessionTurns::CANCEL_REASON if cancel_requested?

        token = register_turn_cancel_token
        begin
          record_user_prompt!(prompt)
          output, cleared = run_bang_input(prompt, token)
          result = { output: PayloadSanitizer.redact_text(output) }
          record_assistant_reply!(result)
          # Claim the terminal outcome before !clear wipes conversation history.
          # A cancel before this claim takes the cancelled path; a cancel after
          # is refused by cancel_turn so turn_cancelled never pairs with a
          # completed bang turn.
          raise Rubik::Orchestrator::CancelledError, SessionTurns::CANCEL_REASON unless claim_turn_finalization!

          # The confirmation belongs in the recorder/UI transcript, but must not
          # seed the next LLM turn with an assistant message after !clear.
          clear_conversation! if cleared
          result
        ensure
          # Bang turns bypass run_loop_with_cleanup, so revoke their
          # TASK_CANCELLATION coeffect here (issue #54).
          revoke_cancel_token!(token)
        end
      end

      def run_bang_input(prompt, token)
        text = prompt.to_s
        parser = Rubik::REPL::CommandParser
        return [MIXED_BLOCK_REFUSAL, false] if parser.bang_mixed_block?(text)

        lines = parser.bang_command_block?(text) ? parser.command_block_lines(text) : [text]
        runner = @shell.command_runner
        cleared = false
        outputs = lines.map do |line|
          Rubik::Orchestrator::CancelledError.check!(token: token, check: -> { cancel_requested? })
          res = runner.run(line)
          cleared = true if res[:status] == :ok && res[:command] == "clear"
          format_bang_result(res)
        end
        [outputs.join("\n"), cleared]
      end

      def format_bang_result(result)
        case result[:status]
        when :ok then result[:output].to_s.strip
        when :unknown, :unsupported, :not_command then result[:error].to_s
        else
          err = result[:error]
          raw_detail = err.respond_to?(:message) ? err.message.to_s : err.to_s
          detail = PayloadSanitizer.redact_paths(PayloadSanitizer.redact_text(raw_detail).to_s).strip
          "Command !#{result[:command]} failed: #{detail.empty? ? err.class.name : detail}"
        end
      end
    end
  end
end
