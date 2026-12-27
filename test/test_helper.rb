# frozen_string_literal: true

ENV["RUBIK_TEST"] = "1"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "minitest/autorun"
require "rack/test"
require "rubik/web"
require_relative "support/web_test_helpers"

Minitest::Test.include(WebTestHelpers)
