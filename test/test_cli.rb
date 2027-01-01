# frozen_string_literal: true

require "net/http"
require "open3"
require "socket"
require "tmpdir"

require_relative "test_helper"

class TestCli < Minitest::Test
  BIN = File.expand_path("../bin/rubik-web", __dir__)
  TOKEN = "cli-secret-token-0123456789"

  def test_version_and_help_work_without_loading_runtime_dependencies
    Dir.mktmpdir("rubik-web-cli-") do |dir|
      File.write(File.join(dir, "rubik.rb"), "raise LoadError, 'runtime gem unavailable'\n")

      out, status = Open3.capture2e(cli_env, RbConfig.ruby, "-I#{dir}", "-rbundler/setup", "-Ilib", BIN, "--version")
      assert status.success?, "expected --version to succeed, got:\n#{out}"
      assert_equal "rubik-web #{Rubik::Web::VERSION}", out.strip

      out, status = Open3.capture2e(cli_env, RbConfig.ruby, "-I#{dir}", "-rbundler/setup", "-Ilib", BIN, "--help")
      assert status.success?, "expected --help to succeed, got:\n#{out}"
      assert_includes out, "Usage: rubik-web [options]"
      assert_includes out, "--token"
      assert_includes out, "--trust-forwarded-proto"
    end
  end

  def test_token_argument_is_scrubbed_from_proc_cmdline_and_authenticates
    assert_token_scrubbed_and_authenticates(["--token", TOKEN])
  end

  def test_equals_form_token_argument_is_scrubbed_from_proc_cmdline_and_authenticates
    assert_token_scrubbed_and_authenticates(["--token=#{TOKEN}"])
  end

  def test_env_token_authenticates_without_argv_exposure
    port = free_port
    pid = spawn_server(["--host", "127.0.0.1", "--port", port.to_s, "--allow-remote"],
                       env: cli_env("RUBIK_WEB_TOKEN" => TOKEN))
    begin
      response = wait_for_health(port, token: TOKEN)
      assert_equal "200", response.code
    ensure
      terminate(pid)
    end
  end

  def test_bind_failure_exits_with_actionable_message_and_no_backtrace
    occupied = TCPServer.new("127.0.0.1", 0)
    port = occupied.addr[1]

    out, status = Open3.capture2e(cli_env, RbConfig.ruby, "-rbundler/setup", "-Ilib", BIN,
                                  "--host", "127.0.0.1", "--port", port.to_s)

    refute status.success?, "expected non-zero exit on EADDRINUSE, got:\n#{out}"
    assert_includes out, "Cannot bind"
    assert_includes out, "To fix"
    refute_includes out, "bin/rubik-web:"
  ensure
    occupied&.close
  end

  private

  def assert_token_scrubbed_and_authenticates(token_args)
    skip "requires Linux /proc" unless File.readable?("/proc/self/cmdline")

    port = free_port
    pid = spawn_server(["--host", "127.0.0.1", "--port", port.to_s, "--allow-remote", *token_args])
    begin
      cmdline = wait_for_cmdline(pid)
      refute_includes cmdline, TOKEN, "token leaked in /proc/<pid>/cmdline: #{cmdline.inspect}"
      assert_includes cmdline, "rubik-web\0"

      response = wait_for_health(port, token: TOKEN)
      assert_equal "200", response.code
    ensure
      terminate(pid)
    end
  end

  def cli_env(extra = {})
    env = ENV.to_h.select { |k, _| k.start_with?("BUNDLE_", "GEM_") || k == "HOME" || k == "PATH" }
    env["BUNDLE_GEMFILE"] = File.expand_path("../Gemfile", __dir__)
    env.merge(extra)
  end

  def free_port
    socket = TCPServer.new("127.0.0.1", 0)
    port = socket.addr[1]
    socket.close
    port
  end

  def spawn_server(args, env: cli_env)
    Process.spawn(env, RbConfig.ruby, "-rbundler/setup", "-Ilib", BIN, *args, out: File::NULL, err: File::NULL)
  end

  def wait_for_cmdline(pid, timeout: 5.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      cmdline = File.binread("/proc/#{pid}/cmdline")
      return cmdline if cmdline.split("\0").first == "rubik-web"

      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
    end
    flunk "server process exited before scrubbing argv"
  rescue Errno::ENOENT, Errno::ESRCH
    retry if Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline

    flunk "server process exited before scrubbing argv"
  end

  def wait_for_health(port, token:, timeout: 5.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      response = Net::HTTP.start("127.0.0.1", port, open_timeout: 0.5, read_timeout: 0.5) do |http|
        http.get("/health", { "Authorization" => "Bearer #{token}" })
      end
      return response if response.code == "200"

      flunk "unexpected /health response: #{response.code} #{response.body}"
    rescue Errno::ECONNREFUSED, Errno::ECONNRESET, Net::OpenTimeout, Net::ReadTimeout
      raise "server did not start on port #{port}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.05
    end
  end

  def terminate(pid)
    Process.kill("TERM", pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end
end
