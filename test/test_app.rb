# frozen_string_literal: true

require_relative "test_helper"

class TestApp < Minitest::Test
  include Rack::Test::Methods

  def app
    Rubik::Web::App.app
  end

  def test_get_root_with_localhost_returns_200
    get "/", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 200, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_includes last_response.body, '<meta name="csrf-token"'
  end

  def test_get_root_with_ipv4_loopback_returns_200
    get "/", {}, { "HTTP_HOST" => "127.0.0.1:4567" }

    assert_equal 200, last_response.status
  end

  def test_get_root_with_ipv6_loopback_returns_200
    get "/", {}, { "HTTP_HOST" => "[::1]:4567" }

    assert_equal 200, last_response.status
  end

  def test_invalid_host_header_returns_403
    get "/", {}, { "HTTP_HOST" => "evil.com" }

    assert_equal 403, last_response.status
  end

  def test_spoofed_suffix_host_header_returns_403
    get "/", {}, { "HTTP_HOST" => "localhost.evil.com" }

    assert_equal 403, last_response.status
  end

  def test_post_without_csrf_token_returns_403
    post "/health", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 403, last_response.status
  end

  def test_post_with_invalid_csrf_token_returns_403
    post "/health", { "_csrf" => "invalid-token" }, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 403, last_response.status
  end

  def test_post_with_valid_csrf_token_returns_200
    get "/", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 200, last_response.status

    token = last_response.body[/<meta name="csrf-token" content="([^"]+)"/, 1]
    refute_nil token

    post "/health", { "_csrf" => token }, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, '"status":"ok"'
  end

  def test_get_health_returns_json_status
    get "/health", {}, { "HTTP_HOST" => "localhost:4567" }

    assert_equal 200, last_response.status
    assert_includes last_response.content_type, "application/json"
    assert_includes last_response.body, '"status":"ok"'
  end
end
