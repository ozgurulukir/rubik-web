# frozen_string_literal: true

module WebTestHelpers
  def fetch_csrf_token(host: "127.0.0.1")
    get "/", {}, { "HTTP_HOST" => host }
    assert_equal 200, last_response.status
    match = last_response.body.match(/<meta name="csrf-token" content="([^"]+)"/)
    refute_nil match, "CSRF token meta tag not found"
    match[1]
  end

  def wait_until(timeout: 5.0, interval: 0.01, message: "Timed out waiting for condition")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      result = yield
      return result if result
      raise message if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep interval
    end
  end

  def join_or_kill(thread, timeout: 2.0)
    return unless thread

    return if thread.join(timeout)

    thread.kill
    thread.join(1)
  end
end
