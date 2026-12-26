# frozen_string_literal: true

require "rack/protection/host_authorization"
require "rack/utils"
require "roda"
require "securerandom"

module Rubik
  module Web
    class App < Roda
      PERMITTED_LOOPBACK_HOSTS = ["localhost", "127.0.0.1", "[::1]", "::1"].freeze
      PUBLIC_ROOT = File.expand_path("../../../public", __dir__)

      use Rack::Protection::HostAuthorization, permitted_hosts: PERMITTED_LOOPBACK_HOSTS

      plugin :sessions,
             secret: SecureRandom.hex(64),
             cookie_options: { httponly: true, same_site: :lax }
      plugin :route_csrf, csrf_failure: :empty_403, require_request_specific_tokens: false
      plugin :streaming
      plugin :json
      plugin :json_parser, content_type_regexp: %r{\Aapplication/json\b}i
      plugin :public, root: PUBLIC_ROOT
      plugin :halt
      plugin :error_handler do |_error|
        response.status = 500
        response["content-type"] = "text/plain; charset=utf-8"
        "Internal Server Error"
      end

      route do |r|
        r.public
        check_csrf!

        r.root do
          r.get do
            response["content-type"] = "text/html; charset=utf-8"
            token = Rack::Utils.escape_html(csrf_token)
            <<~HTML
              <!DOCTYPE html>
              <html lang="en">
              <head>
                <meta charset="utf-8">
                <meta name="viewport" content="width=device-width, initial-scale=1">
                <meta name="csrf-token" content="#{token}">
                <title>rubik-web</title>
              </head>
              <body>
                <main id="app">rubik-web #{Rack::Utils.escape_html(VERSION)}</main>
              </body>
              </html>
            HTML
          end

          r.post do
            { status: "ok" }
          end
        end

        r.on "health" do
          r.get do
            { status: "ok", version: VERSION }
          end

          r.post do
            { status: "ok" }
          end
        end
      end
    end
  end
end
