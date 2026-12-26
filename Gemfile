# frozen_string_literal: true

source "https://rubygems.org"

gemspec

# Local development against sibling ../rubik checkout.
# Remove or comment out before releasing to RubyGems.
gem "rubik", path: "../rubik"

group :development, :test do
  gem "minitest", "~> 5.20"
  gem "rack-test", "~> 2.2"
  gem "rake", "~> 13.2"
  gem "rubocop", "~> 1.75"
end
