# frozen_string_literal: true

require_relative "lib/rubik/web/version"

Gem::Specification.new do |spec|
  spec.name          = "rubik-web"
  spec.version       = Rubik::Web::VERSION
  spec.authors       = ["Özgür Ulukır", "Rubik Team"]
  spec.email         = ["info@rubik.dev"]

  spec.summary       = "Zero-build Web UI for the Rubik AI coding agent"
  spec.description   = "Pure-Ruby Web UI for the Rubik AI coding agent runtime built on Roda 3, Puma 8, Rack 3 SSE, and diff2html."
  spec.homepage      = "https://github.com/ozgurulukir/rubik-web"
  spec.license       = "MIT"

  spec.required_ruby_version = ">= 3.4.0"

  spec.files = Dir.chdir(__dir__) do
    Dir[
      "lib/**/*.rb",
      "public/**/*",
      "views/**/*",
      "bin/rubik-web",
      "README.md",
      "LICENSE*",
      "CHANGELOG.md",
      "SECURITY.md",
      "docs/**/*"
    ].select { |f| File.file?(f) }.sort
  end
  spec.bindir        = "bin"
  spec.executables   = ["rubik-web"]
  spec.require_paths = ["lib"]

  spec.add_dependency "puma", "~> 8.2"
  spec.add_dependency "rack-protection", "~> 4.1"
  spec.add_dependency "roda", "~> 3.111"
  spec.add_dependency "rubik", "~> 0.28.0"

  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/main/CHANGELOG.md"
  spec.metadata["rubygems_mfa_required"] = "true"
end
