# frozen_string_literal: true

require "English"
require_relative "lib/rubik/web/version"

Gem::Specification.new do |spec|
  spec.name          = "rubik-web"
  spec.version       = Rubik::Web::VERSION
  spec.authors       = ["Özgür Ulukır", "Rubik Team"]
  spec.email         = ["info@rubik.dev"]

  spec.summary       = "Zero-build Web UI for the Rubik AI coding agent"
  spec.description   = "Pure-Ruby Web UI for the Rubik AI coding agent runtime built on Roda 3, Puma 8, Rack 3 SSE, Datastar, and diff2html."
  spec.homepage      = "https://github.com/ozgurulukir/rubik-web"
  spec.license       = "MIT"

  spec.required_ruby_version = ">= 3.4.0"

  git_files = Dir.chdir(__dir__) { `git ls-files -z 2>/dev/null`.split("\x0") }
  spec.files = if $CHILD_STATUS&.success? && !git_files.empty?
                 git_files.select do |f|
                   File.file?(File.join(__dir__, f)) &&
                     f.match?(%r{\A(lib/|public/|views/|bin/rubik-web\z|docs/|README\.md\z|LICENSE|CHANGELOG\.md\z)})
                 end
               else
                 Dir[
                   "lib/**/*.rb",
                   "public/**/*",
                   "views/**/*",
                   "bin/rubik-web",
                   "README.md",
                   "LICENSE*",
                   "CHANGELOG.md",
                   "docs/**/*.md"
                 ].select { |f| File.file?(f) }
               end
  spec.bindir        = "bin"
  spec.executables   = ["rubik-web"]
  spec.require_paths = ["lib"]

  spec.add_dependency "puma", "~> 8.2"
  spec.add_dependency "rack-protection", "~> 4.1"
  spec.add_dependency "roda", "~> 3.111"
  spec.add_dependency "rubik", ">= 0.24.0"

  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/main/CHANGELOG.md"
  spec.metadata["rubygems_mfa_required"] = "true"
end
