# frozen_string_literal: true

module Rubik
  module Web
    class ModelService
      def self.allowlist_for(config)
        return [] if config.nil?

        entries = []
        raw_models = config.respond_to?(:[]) ? config[:models] : nil

        if raw_models.is_a?(Hash)
          raw_models.each do |role_key, spec|
            next unless spec.is_a?(Hash)

            entry = allowlisted_entry(role_key, spec)
            entries << entry if entry
          end
        end

        if entries.empty? && config.respond_to?(:model_spec)
          spec = config.model_spec(:default)
          entry = allowlisted_entry("default", spec) if spec.is_a?(Hash)
          entries << entry if entry
        end

        entries
      end

      def self.allowlisted_entry(role_key, spec)
        name = (spec["name"] || spec[:name]).to_s.strip
        return nil if name.empty?

        provider = (spec["provider"] || spec[:provider]).to_s.strip
        {
          role: role_key.to_s,
          provider: provider,
          name: name
        }
      end
      private_class_method :allowlisted_entry

      def initialize(session)
        @session = session
      end

      def list_models
        models = extract_allowlisted_models(@session.config)
        active_role = @session.active_role || "default"
        active_model = @session.active_model || default_model_name(models, active_role)

        {
          session_id: @session.id,
          active_model: active_model,
          active_role: active_role,
          models: models
        }
      end

      def switch_model(model: nil, role: nil)
        clean_model = normalize_param(model)
        clean_role = normalize_param(role)

        raise ArgumentError, "Cannot switch model because neither 'model' nor 'role' was provided." if clean_model.nil? && clean_role.nil?

        models = extract_allowlisted_models(@session.config)
        resolved_model = clean_model
        if clean_role
          matched = models.find { |m| m[:role] == clean_role }
          if matched
            resolved_model ||= matched[:name]
          elsif !models.empty?
            available = models.map { |m| m[:role] }.join(", ")
            raise ArgumentError, "Cannot switch to unknown role '#{clean_role}'. Available roles: #{available}."
          end
        end

        @session.set_model!(model: resolved_model, role: clean_role)
        list_models
      end

      private

      def normalize_param(value)
        return nil if value.nil?

        str = value.to_s.strip
        str.empty? ? nil : str
      end

      def extract_allowlisted_models(config)
        self.class.allowlist_for(config)
      end

      def default_model_name(models, active_role)
        matched = models.find { |m| m[:role] == active_role } || models.first
        matched ? matched[:name] : "default"
      end
    end
  end
end
