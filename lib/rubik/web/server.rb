# frozen_string_literal: true

require "puma"
require "puma/server"
require "rbconfig"
require "socket"

require_relative "browser_auth"
require_relative "request_size_limit"
require_relative "server_validation"
require_relative "server_hosts"

module Rubik
  module Web
    class Server
      include ServerValidation
      include ServerHosts

      LOOPBACK_HOSTS = ["127.0.0.1", "localhost", "::1", "[::1]"].freeze
      # #58: a token configured for non-loopback/remote use must meet this
      # minimum length and basic diversity. Loopback-only mode (no token, or
      # a local token) is intentionally exempt and unchanged.
      MIN_REMOTE_TOKEN_LENGTH = 16
      MIN_REMOTE_TOKEN_DISTINCT_CHARS = 8
      MIN_REMOTE_TOKEN_CHAR_CLASSES = 2
      REMOTE_TOKEN_CHAR_CLASSES = [/[a-z]/, /[A-Z]/, /[0-9]/, /[^A-Za-z0-9]/].freeze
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
                     max_request_bytes: RequestSizeLimit::DEFAULT_LIMIT, trust_forwarded_proto: false)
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
        @trust_forwarded_proto = trust_forwarded_proto == true
        @shutdown_mutex = Mutex.new
        @shutdown_called = false
        @puma_server = nil

        validate_options!
        @permitted_hosts = permitted_hosts
        @custom_app = !app.nil?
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
        puma = @shutdown_mutex.synchronize do
          @shutdown_called = false
          Puma::Server.new(@rack_app).tap { |server| @puma_server = server }
        end
        read_io, write_io = IO.pipe
        signal_thread = nil
        previous_traps = nil
        begin
          # Listener creation and run decision must be atomic relative to
          # #stop: otherwise a stop after Puma::Server.new but before #run
          # leaves the bound listener open with no server thread to close it.
          server_thread = @shutdown_mutex.synchronize do
            next if @shutdown_called

            puma.add_tcp_listener(@host, @port)
            signal_thread = Thread.new do
              if read_io.read(1)
                run_shutdown_callback
                puma.stop
              end
            rescue IOError
              nil
            end
            previous_traps = install_signal_traps(write_io)
            puma.run(true)
          end
          return unless server_thread

          open_browser if @open_browser
          server_thread.join
        ensure
          restore_signal_traps(previous_traps) if previous_traps
          write_io&.close unless write_io&.closed?
          signal_thread&.join(1)
          read_io&.close unless read_io&.closed?
          @shutdown_mutex.synchronize { @puma_server = nil if @puma_server.equal?(puma) }
          run_shutdown_callback
        end
      end

      def stop
        puma = @shutdown_mutex.synchronize { @puma_server }
        run_shutdown_callback
        puma&.stop(true)
      end

      private

      def build_rack_app
        inner = if @auth_token.empty?
                  @app
                else
                  BrowserAuth.new(@app, token: @auth_token, trust_forwarded_proto: @trust_forwarded_proto)
                end
        # App.build embeds HostAuthorization; a custom app passed via
        # Server.new(app:) does not. Also cover the unauthenticated /auth
        # login page. Every request must be host-validated (AGENTS §4).
        inner = SecurityAuditMiddleware.new(inner, mode: :host_authorization, permitted_hosts: @permitted_hosts) if @custom_app || !@auth_token.empty?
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
