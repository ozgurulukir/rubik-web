# frozen_string_literal: true

ENV["RUBIK_TEST"] = "1"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "rack/test"
require "rubik/web"
require_relative "support/web_test_helpers"

# Rubik's default storage root (~/.rubik/rubikstorage) must never be written
# to during tests: every session now builds a shared Storage::Store.
TEST_HOME = Dir.mktmpdir("rubik-web-test-home-")
ENV["HOME"] = TEST_HOME
Minitest.after_run { FileUtils.rm_rf(TEST_HOME) }

Minitest::Test.include(WebTestHelpers)
