# frozen_string_literal: true

module Rubik
  module Web
    # Model/role assignment validation against the config allowlist for
    # Session (see ModelService.allowlist_for).
    module SessionModelAssignment
      private

      # Validates a requested model/role assignment against the config
      # allowlist (see ModelService.allowlist_for) and returns the new
      # [model, role] pair. A request that defines a new state must match
      # an allowlisted entry exactly once resolved (role+model pair, or
      # the role's configured model, or the model alone when it is
      # unambiguous); an empty pair keeps the current state unchanged.
      # When no allowlist can be extracted (e.g. stub configs), any
      # non-empty model/role pair is accepted.
      def validated_model_assignment(model, role)
        raise ArgumentError, "Model cannot be empty." if !model.nil? && model.to_s.strip.empty?
        raise ArgumentError, "Role cannot be empty." if !role.nil? && role.to_s.strip.empty?

        new_model = model&.to_s&.strip
        new_role = role&.to_s&.strip

        return [@model, @role] if new_model.nil? && new_role.nil?

        entries = ModelService.allowlist_for(@config)
        return [new_model || @model, new_role || @role] if entries.empty?

        entry = match_allowlisted_entry(entries, new_model, new_role)
        unless entry
          raise ArgumentError,
                allowlist_mismatch_message(new_model, new_role, entries)
        end

        [new_model || entry[:name], new_role || entry[:role]]
      end

      def match_allowlisted_entry(entries, model, role)
        candidates = entries
        candidates = candidates.select { |e| e[:role] == role } if role
        if model&.include?("/")
          provider, name = model.split("/", 2)
          candidates = candidates.select { |e| e[:provider] == provider && e[:name] == name }
        elsif model
          candidates = candidates.select { |e| e[:name] == model }
        end
        candidates.first if candidates.size == 1
      end

      def allowlist_mismatch_message(model, role, entries)
        available = entries.map { |e| "#{e[:provider]}/#{e[:name]} (#{e[:role]})" }.join(", ")
        requested = []
        requested << "role '#{role}'" if role
        requested << "model '#{model}'" if model
        "Cannot switch model: #{requested.join(' + ')} does not match any allowlisted model. Available: #{available}."
      end
    end
  end
end
