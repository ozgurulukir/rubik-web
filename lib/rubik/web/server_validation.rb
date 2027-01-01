# frozen_string_literal: true

module Rubik
  module Web
    # Constructor-time option validation for Server: port parsing, host /
    # root / auth-token / binding / request-size checks. All checks fail
    # closed with an ArgumentError naming the fix.
    module ServerValidation
      private

      def parse_port(value)
        port_num = begin
          value.is_a?(Integer) ? value : Integer(value, 10)
        rescue TypeError, ArgumentError
          raise ArgumentError,
                "Cannot parse port '#{value}' because it is not an integer. " \
                "To fix, pass a port number between #{Server::PORT_RANGE.min} and #{Server::PORT_RANGE.max}."
        end
        return port_num if Server::PORT_RANGE.cover?(port_num)

        raise ArgumentError,
              "Cannot bind to port #{port_num} because it is outside #{Server::PORT_RANGE.min}..#{Server::PORT_RANGE.max}. " \
              "To fix, pass a valid TCP port number."
      end

      def validate_options!
        validate_host!
        validate_root!
        validate_auth_token!
        validate_token_strength!
        validate_binding!
        validate_request_size!
      end

      def validate_request_size!
        RequestSizeLimit.validate_max_bytes!(@max_request_bytes)
      end

      # Fail closed when a token was explicitly supplied (via --token,
      # RUBIK_WEB_TOKEN, or auth_token:) but is empty/whitespace-only.
      # Omitted token (nil) remains the documented loopback no-auth mode;
      # validate_binding! separately requires a real token for remote binds.
      def validate_auth_token!
        return unless @auth_token_configured
        return unless @auth_token.empty?

        raise ArgumentError,
              "Cannot start server because auth_token was provided but is empty or whitespace-only: " \
              "no usable authentication token was supplied. " \
              "To fix, pass a non-empty auth_token (or unset --token / RUBIK_WEB_TOKEN to run " \
              "loopback without authentication)."
      end

      def validate_host!
        return unless @host.empty?

        raise ArgumentError,
              "Cannot start server because host is empty. To fix, pass a valid host such as 127.0.0.1."
      end

      def validate_root!
        return if File.directory?(@root)

        raise ArgumentError,
              "Cannot start server because workspace root '#{@root}' does not exist or is not a directory. " \
              "To fix, pass an existing directory via --root."
      end

      def validate_binding!
        return if loopback?

        token_present = !@auth_token.to_s.strip.empty?
        return if @allow_remote && token_present && strong_token?

        raise ArgumentError,
              "Cannot bind to non-loopback host '#{@host}' without explicit remote opt-in and authentication token. " \
              "To fix, pass allow_remote: true with a strong auth_token " \
              "(at least #{Server::MIN_REMOTE_TOKEN_LENGTH} characters with sufficient diversity) " \
              "or bind to 127.0.0.1."
      end

      # Remote tokens must resist online guessing (#58): length alone accepts
      # predictable strings like "aaaaaaaaaaaaaaaa" or "1234567890123456", so
      # require distinct characters and at least two character classes too.
      # Short/low-diversity tokens raise a dedicated error before the generic
      # remote-opt-in check so the operator sees the real problem.
      def validate_token_strength!
        return unless @allow_remote
        return if loopback?
        return if @auth_token.empty?
        return if strong_token?

        raise ArgumentError,
              "Cannot start server because auth_token is too weak for non-loopback binding: " \
              "requires at least #{Server::MIN_REMOTE_TOKEN_LENGTH} characters, " \
              "#{Server::MIN_REMOTE_TOKEN_DISTINCT_CHARS} distinct characters, and " \
              "#{Server::MIN_REMOTE_TOKEN_CHAR_CLASSES} character classes " \
              "(lowercase, uppercase, digits, symbols). " \
              "To fix, pass a randomly generated auth_token meeting these requirements " \
              "(or omit it and bind to 127.0.0.1 for loopback-only use)."
      end

      def strong_token?
        token = @auth_token
        return false if token.length < Server::MIN_REMOTE_TOKEN_LENGTH
        return false if token.chars.uniq.size < Server::MIN_REMOTE_TOKEN_DISTINCT_CHARS

        Server::REMOTE_TOKEN_CHAR_CLASSES.count { |pattern| token.match?(pattern) } >= Server::MIN_REMOTE_TOKEN_CHAR_CLASSES
      end
    end
  end
end
