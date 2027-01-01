# frozen_string_literal: true

ENV["RUBIK_TEST"] = "1"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "minitest/autorun"
require "minitest/mock"
require "tmpdir"
require "fileutils"
require "rack/test"
require "rubik/web"
require_relative "support/web_test_helpers"

# Preserve the user's XDG cache directory before redirecting HOME so
# tree_sitter_language_pack reuses cached grammars instead of downloading
# them into TEST_HOME on every test run.
home = ENV.fetch("HOME", "")
if ENV["XDG_CACHE_HOME"].to_s.empty? && !home.empty?
  default_cache = File.join(home, ".cache")
  ENV["XDG_CACHE_HOME"] = default_cache if File.directory?(default_cache)
end

# Rubik's default storage root (~/.rubik/rubikstorage) must never be written
# to during tests: every session now builds a shared Storage::Store.
TEST_HOME = Dir.mktmpdir("rubik-web-test-home-")
ENV["HOME"] = TEST_HOME
Minitest.after_run { FileUtils.rm_rf(TEST_HOME) }

Minitest::Test.include(WebTestHelpers)
