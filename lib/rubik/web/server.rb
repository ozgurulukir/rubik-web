# frozen_string_literal: true

require "puma"
require "puma/server"
require "rack/utils"
require "rbconfig"

module Rubik
  module Web
    class Server
      LOOPBACK_HOSTS = ["127.0.0.1", "localhost", "::1", "[::1]"].freeze
      PORT_RANGE = (0..65_535)

      class BearerAuth
        BEARER_PATTERN = /\ABearer\s++(.+)\z/i

        def initialize(app, token:)
          @app = app
          @token = token
        end

        def call(env)
          header = env["HTTP_AUTHORIZATION"].to_s
          match = BEARER_PATTERN.match(header)
          provided = match ? match[1] : ""

          unless !provided.empty? && Rack::Utils.secure_compare(provided, @token)
            return [
              401,
              {
                "content-type" => "text/plain; charset=utf-8",
                "www-authenticate" => 'Bearer realm="rubik-web"'
              },
              ["Unauthorized"]
            ]
          end

          @app.call(env)
        end
      end

      attr_reader :host, :port, :root, :allow_remote, :rack_app, :session_manager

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
                     open_browser: false, browser_opener: nil)
        @host = host.to_s.strip
        @port = parse_port(port)
        @root = File.expand_path(root.to_s)
        @allow_remote = allow_remote == true
        @auth_token = auth_token.to_s.strip
        @on_shutdown = on_shutdown
        @open_browser = open_browser == true
        @browser_opener = browser_opener
        @shutdown_mutex = Mutex.new
        @shutdown_called = false
        @puma_server = nil

        validate_options!
        if app
          @session_manager = session_manager
          @app = app
        else
          @session_manager = session_manager || SessionManager.new(default_root_dir: @root)
          @app = App.build(session_manager: @session_manager).freeze.app
        end
        @rack_app = @auth_token.empty? ? @app : BearerAuth.new(@app, token: @auth_token)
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
        warn "Warning: could not open browser (#{e.message})"
        false
      end

      def start
        puma = Puma::Server.new(@rack_app)
        puma.add_tcp_listener(@host, @port)
        previous_traps = install_signal_traps(puma)
        server_thread = puma.run(true)
        @puma_server = puma
        open_browser if @open_browser
        server_thread.join
      ensure
        restore_signal_traps(previous_traps) if previous_traps
        run_shutdown_callback
      end

      def stop
        @puma_server&.stop(true)
        run_shutdown_callback
      end

      private

      def parse_port(value)
        port_num = value.is_a?(Integer) ? value : Integer(value, 10)
        return port_num if PORT_RANGE.cover?(port_num)

        raise ArgumentError,
              "Cannot bind to port #{port_num} because it is outside #{PORT_RANGE.min}..#{PORT_RANGE.max}. " \
              "To fix, pass a valid TCP port number."
      rescue TypeError, ArgumentError => e
        raise if e.message.start_with?("Cannot bind to port")

        raise ArgumentError,
              "Cannot parse port '#{value}' because it is not an integer. " \
              "To fix, pass a port number between #{PORT_RANGE.min} and #{PORT_RANGE.max}."
      end

      def validate_options!
        validate_host!
        validate_root!
        validate_binding!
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
        return if @allow_remote && token_present

        raise ArgumentError,
              "Cannot bind to non-loopback host '#{@host}' without explicit remote opt-in and authentication token. " \
              "To fix, pass allow_remote: true with a non-empty auth_token, or bind to 127.0.0.1."
      end

      def install_signal_traps(puma)
        ["INT", "TERM"].to_h do |sig|
          [sig, Signal.trap(sig) { puma.stop }]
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
