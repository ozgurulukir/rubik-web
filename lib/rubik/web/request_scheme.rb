# frozen_string_literal: true

module Rubik
  module Web
    # Single source of truth for the trusted request scheme. Rack's
    # Rack::Request#scheme honors X-Forwarded-Proto / X-Forwarded-Ssl /
    # HTTPS unconditionally, which would let an untrusted client flip
    # cookie Secure flags (including Roda's session cookie used by CSRF)
    # and login Origin checks. Only the explicit opt-in first hop of
    # X-Forwarded-Proto may upgrade an http request to https.
    module RequestScheme
      TRUST_ENV_KEY = "rubik.trust_forwarded_proto"

      module_function

      def trust!(env, trust_forwarded_proto)
        env[TRUST_ENV_KEY] = trust_forwarded_proto == true
      end

      def trusted?(env)
        env[TRUST_ENV_KEY] == true
      end

      def scheme_for(env)
        scheme = env["rack.url_scheme"].to_s.strip.downcase
        return scheme if scheme == "https" || !trusted?(env)

        forwarded = env["HTTP_X_FORWARDED_PROTO"].to_s.split(",", 2).first.to_s.strip.downcase
        forwarded == "https" ? "https" : scheme
      end

      def https?(env)
        scheme_for(env) == "https"
      end
    end
  end
end
