# frozen_string_literal: true

require "rubik"
require_relative "web/version"
require_relative "web/app"
require_relative "web/server"

module Rubik
  module Web
    class Error < Rubik::Error; end
  end
end
