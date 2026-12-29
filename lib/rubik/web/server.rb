# frozen_string_literal: true

require "puma"
require "puma/server"
require "rack/protection/host_authorization"
require "rbconfig"
require "socket"

require_relative "browser_auth"
require_relative "request_size_limit"

module Rubik
  module Web
    class Server
      LOOPBACK_HOSTS = ["127.0.0.1", "localhost", "::1", "[::1]"].freeze
      # #58: a token configured for non-loopback/remote use must meet this
      # minimum length. Loopback-only mode (no token, or a local token) is
      # intentionally exempt and unchanged.
      MIN_REMOTE_TOKEN_LENGTH = 16
      PORT_RANGE = (0..65_535)
      BrowserAuth = Rubik::Web::BrowserAuth

      attr_reader :host, :port, :root, :allow_remote, :allow_unsafe_tools, :rack_app, :session_manager,
                  :max_request_bytes

      def self.browser_command(target_url, host_os: RbConfig::CONFIG["host_os"].to_s)
        case host_os
        when /darwin/i
          ["open", target_url]
        when /mswin|mingw|cygwin/i
          ["rundll32", "url.dll,FileProtocolHandler", target_url]
        else
          ["xdg-open", target_url]
        end
      end

      def initialize(app: nil, session_manager: nil, host: "127.0.0.1", port: 4567, root: Dir.pwd,
                     allow_remote: false, auth_token: nil, on_shutdown: nil,
                     open_browser: false, browser_opener: nil, allow_unsafe_tools: false,
                     max_request_bytes: RequestSizeLimit::DEFAULT_LIMIT)
        @host = host.to_s.strip
        @port = parse_port(port)
        @root = File.expand_path(root.to_s)
        @allow_remote = allow_remote == true
        @allow_unsafe_tools = allow_unsafe_tools == true
        # Preserve explicitly-provided vs omitted distinction (#44): nil
        # means intentional loopback no-auth; "" / whitespace-only is a
        # misconfiguration that must fail loudly, not silently disable auth.
        @auth_token_configured = !auth_token.nil?
        @auth_token = auth_token.to_s.strip
        @on_shutdown = on_shutdown
        @open_browser = open_browser == true
        @browser_opener = browser_opener
        @max_request_bytes = max_request_bytes
        @shutdown_mutex = Mutex.new
        @shutdown_called = false
        @puma_server = nil

        validate_options!
        @permitted_hosts = permitted_hosts
        if app
          @session_manager = session_manager
          @app = app
        else
          @session_manager = session_manager || SessionManager.new(
            default_root_dir: @root,
            allow_unsafe_tools: @allow_unsafe_tools
          )
          @app = App.build(
            session_manager: @session_manager,
            permitted_hosts: @permitted_hosts,
            max_request_bytes: @max_request_bytes
          ).freeze.app
        end
        @rack_app = build_rack_app
      end

      def loopback?
        LOOPBACK_HOSTS.include?(@host.downcase)
      end

      def url
        formatted_host = @host.include?(":") && !@host.start_with?("[") ? "[#{@host}]" : @host
        "http://#{formatted_host}:#{@port}"
      end

      def open_browser(target_url = url)
        return @browser_opener.call(target_url) if @browser_opener

        cmd = self.class.browser_command(target_url)
        pid = Process.spawn(*cmd, out: File::NULL, err: File::NULL)
        Process.detach(pid)
        true
      rescue SystemCallError => e
        warn "Warning: could not open browser (#{PayloadSanitizer.redact_error_message(e)})"
        false
      end

      def start
        @shutdown_mutex.synchronize { @shutdown_called = false }
        puma = Puma::Server.new(@rack_app)
        puma.add_tcp_listener(@host, @port)
        read_io, write_io = IO.pipe
        signal_thread = Thread.new do
          if read_io.read(1)
            run_shutdown_callback
            puma.stop
          end
        rescue IOError
          nil
        end
        previous_traps = install_signal_traps(write_io)
        @puma_server = puma
        server_thread = puma.run(true)
        open_browser if @open_browser
        server_thread.join
      ensure
        restore_signal_traps(previous_traps) if previous_traps
        write_io&.close unless write_io&.closed?
        signal_thread&.join(1)
        read_io&.close unless read_io&.closed?
        @puma_server = nil
        run_shutdown_callback
      end

      def stop
        run_shutdown_callback
        @puma_server&.stop(true)
      end

      private

      def parse_port(value)
        port_num = begin
          value.is_a?(Integer) ? value : Integer(value, 10)
        rescue TypeError, ArgumentError
          raise ArgumentError,
                "Cannot parse port '#{value}' because it is not an integer. " \
                "To fix, pass a port number between #{PORT_RANGE.min} and #{PORT_RANGE.max}."
        end
        return port_num if PORT_RANGE.cover?(port_num)

        raise ArgumentError,
              "Cannot bind to port #{port_num} because it is outside #{PORT_RANGE.min}..#{PORT_RANGE.max}. " \
              "To fix, pass a valid TCP port number."
      end

      def build_rack_app
        inner = if @auth_token.empty?
                  @app
                else
                  auth = BrowserAuth.new(@app, token: @auth_token)
                  # HostAuthorization must also cover the unauthenticated /auth login page.
                  Rack::Protection::HostAuthorization.new(auth, permitted_hosts: @permitted_hosts, logging: false)
                end
        capped(inner)
      end

      # Outermost wrap so every entry path is capped before Host/Auth/
      # CSRF handling reads the body: App.build apps (already capped
      # internally, same limit — the outer pass is a cheap no-content
      # re-read), custom apps via Server.new(app:) that never saw
      # App.build, and BrowserAuth's login POST.
      def capped(inner)
        RequestSizeLimit.new(inner, max_bytes: @max_request_bytes)
      end

      def permitted_hosts
        hosts = App::PERMITTED_LOOPBACK_HOSTS.dup
        if @allow_remote
          hosts.concat(wildcard_bind? ? interface_hosts : [])
          hosts.concat(configured_hosts)
        end
        normalized = hosts.map { |host| host.to_s.strip }.reject(&:empty?).uniq.freeze
        # Defense-in-depth only: unreachable under current construction, as
        # hosts always starts as PERMITTED_LOOPBACK_HOSTS.dup and Server.new
        # has no permitted_hosts parameter. The real fail-closed guard is
        # in App.build (app.rb).
        if normalized.empty?
          raise ArgumentError,
                "Cannot start server because permitted_hosts is empty. " \
                "To fix, bind to a loopback host."
        end

        normalized
      end

      def wildcard_bind?
        ["0.0.0.0", "::", "[::]"].include?(@host.downcase)
      end

      def interface_hosts
        Socket.ip_address_list.filter_map do |addr|
          next if addr.ipv4_loopback? || addr.ipv6_loopback? || addr.ipv6_linklocal? ||
                  addr.ipv6_unspecified? || addr.ipv4_multicast? || addr.ipv6_multicast?

          ip = addr.ip_address.downcase
          ip.include?(":") ? "[#{ip}]" : ip
        end
      rescue SocketError
        []
      end

      def configured_hosts
        normalized = @host.downcase.delete_prefix("[").delete_suffix("]")
        normalized.include?(":") ? [normalized, "[#{normalized}]"] : [normalized]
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
              "To fix, pass allow_remote: true with an auth_token of at least #{MIN_REMOTE_TOKEN_LENGTH} characters, " \
              "or bind to 127.0.0.1."
      end

      # Remote tokens must be long enough to resist online guessing (#58);
      # short tokens raise a dedicated error before the generic
      # remote-opt-in check so the operator sees the real problem.
      def validate_token_strength!
        return unless @allow_remote
        return if loopback?
        return if @auth_token.empty?
        return if strong_token?

        raise ArgumentError,
              "Cannot start server because auth_token is too short for non-loopback binding: " \
              "#{@auth_token.length} characters supplied, at least #{MIN_REMOTE_TOKEN_LENGTH} required. " \
              "To fix, pass an auth_token of at least #{MIN_REMOTE_TOKEN_LENGTH} characters " \
              "(or omit it and bind to 127.0.0.1 for loopback-only use)."
      end

      def strong_token?
        @auth_token.length >= MIN_REMOTE_TOKEN_LENGTH
      end

      def install_signal_traps(write_io)
        ["INT", "TERM"].to_h do |sig|
          handler = Signal.trap(sig) do
            write_io.write_nonblock(".")
          rescue IOError, Errno::EAGAIN, Errno::EPIPE
            nil
          end
          [sig, handler]
        end
      end

      def restore_signal_traps(previous_traps)
        previous_traps.each do |sig, handler|
          Signal.trap(sig, handler) if handler
        end
      end

      def run_shutdown_callback
        callback = @shutdown_mutex.synchronize do
          return if @shutdown_called

          @shutdown_called = true
          @on_shutdown
        end
        @session_manager&.dispose_all!
        callback&.call
      end
    end
  end
end
