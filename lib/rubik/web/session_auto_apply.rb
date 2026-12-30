# frozen_string_literal: true

module Rubik
  module Web
    # Explicit per-session auto-apply policy for Session. Kept in memory
    # only: never writes ~/.rubik config and never defaults to auto-apply.
    module SessionAutoApply
      def auto_apply_mode
        @state_mutex.synchronize { @auto_apply_mode }
      end

      def set_auto_apply_mode!(mode)
        normalized = mode.to_s.downcase
        raise ArgumentError, "Invalid auto-apply mode '#{mode}'. Allowed: #{Session::AUTO_APPLY_MODES.join(', ')}." unless Session::AUTO_APPLY_MODES.include?(normalized)

        @config_sync_mutex.synchronize do
          @state_mutex.synchronize do
            raise Session::DisposedError, "Cannot change auto-apply policy because session #{@id} is disposed." if @disposed
            raise Session::TurnInProgressError, "Cannot change auto-apply policy while a turn is active for session #{@id}." if @turn_active
          end

          rollback = sync_auto_apply_config!(normalized)
          commit_error = @state_mutex.synchronize do
            if @disposed
              Session::DisposedError.new("Cannot change auto-apply policy because session #{@id} is disposed.")
            elsif @turn_active
              Session::TurnInProgressError.new("Cannot change auto-apply policy while a turn is active for session #{@id}.")
            else
              @auto_apply_mode = normalized
              nil
            end
          end
          if commit_error
            rollback&.call
            raise commit_error
          end
        end
        @broadcaster&.publish(
          event: "buffer_updated",
          data: PayloadSanitizer.sanitize(session_id: @id, action: "auto_apply_mode", mode: normalized)
        )
        normalized
      end

      def auto_apply_allowed?(trigger, tool: nil)
        Rubik::Orchestrator::AutoApply.apply?(@config, trigger: trigger, tool: tool, mode: auto_apply_mode)
      end

      # True when env/project/global config forbids model-initiated apply_buffer.
      def model_apply_forbidden_by_config?
        @config_forbids_model_apply == true
      end

      # True when the model is permitted to invoke apply_buffer in this session.
      def model_can_apply?
        @state_mutex.synchronize { @auto_apply_mode != "manual" && !@config_forbids_model_apply }
      end
    end
  end
end
