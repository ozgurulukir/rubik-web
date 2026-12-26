# frozen_string_literal: true

ENV["RUBIK_TEST"] = "1"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "minitest/autorun"
require "rack/test"
require "rubik/web"
