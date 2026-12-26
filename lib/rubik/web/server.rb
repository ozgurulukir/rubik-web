# frozen_string_literal: true

require "puma"
require "puma/server"
require "rack/utils"

module Rubik
  module Web
    class Server
      LOOPBACK_HOSTS = ["127.0.0.1", "localhost", "::1", "[::1]"].freeze

      class BearerAuth
        BEARER_PATTERN = /\ABearer\s+(.+)\z/i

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

      def initialize(app: nil, session_manager: nil, host: "127.0.0.1", port: 4567, root: Dir.pwd,
                     allow_remote: false, auth_token: nil, on_shutdown: nil)
        @host = host.to_s.strip
        @port = Integer(port)
        @root = File.expand_path(root)
        @allow_remote = allow_remote == true
        @auth_token = auth_token.to_s.strip
        @on_shutdown = on_shutdown
        @shutdown_mutex = Mutex.new
        @shutdown_called = false
        @puma_server = nil

        validate_binding!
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

      def start
        @puma_server = Puma::Server.new(@rack_app)
        @puma_server.add_tcp_listener(@host, @port)
        install_signal_traps
        @puma_server.run(background: false)
      ensure
        run_shutdown_callback
      end

      def stop
        @puma_server&.stop(true)
        run_shutdown_callback
      end

      private

      def validate_binding!
        return if loopback?

        token_present = !@auth_token.to_s.strip.empty?
        return if @allow_remote && token_present

        raise ArgumentError,
              "Cannot bind to non-loopback host '#{@host}' without explicit remote opt-in and authentication token. " \
              "To fix, pass allow_remote: true with a non-empty auth_token, or bind to 127.0.0.1."
      end

      def install_signal_traps
        ["INT", "TERM"].each do |sig|
          Signal.trap(sig) { @puma_server&.stop }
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
