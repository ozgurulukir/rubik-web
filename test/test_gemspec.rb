# frozen_string_literal: true

require_relative "test_helper"
require "rubygems"

class TestGemspec < Minitest::Test
  GEMSPEC_PATH = File.expand_path("../rubik-web.gemspec", __dir__)

  def setup
    @spec = Gem::Specification.load(GEMSPEC_PATH)
  end

  def test_gemspec_loads_and_includes_required_files
    refute_nil @spec, "Expected rubik-web.gemspec to load cleanly"

    files = @spec.files
    assert_includes files, "lib/rubik/web.rb"
    assert_includes files, "bin/rubik-web"
    assert_includes files, "views/index.erb"
    assert_includes files, "views/partials/_session_badge.erb"
    assert_includes files, "views/partials/_tasks.erb"
    assert_includes files, "views/partials/_dmesg.erb"
    assert_includes files, "views/partials/_buffer_recovery.erb"
    assert_includes files, "views/partials/_history.erb"
    assert_includes files, "views/partials/_subagents.erb"
    assert_includes files, "views/partials/_approval_card.erb"
    assert_includes files, "views/partials/_quality_actions.erb"
    assert_includes files, "views/partials/_goal_banner.erb"
    assert_includes files, "views/partials/_buffer_panel.erb"
    assert_includes files, "views/partials/_sidebar.erb"
    assert_includes files, "views/partials/_stream_pane.erb"
    assert_includes files, "views/partials/_review_pane.erb"
    assert_includes files, "views/partials/_changes_panel.erb"
    assert_includes files, "views/partials/_page_footer.erb"
    assert_includes files, "lib/rubik/web/partial_presenters.rb"
    assert_includes files, "lib/rubik/web/partial_presenters_sessions.rb"
    assert_includes files, "lib/rubik/web/partial_presenters_subagents.rb"
    assert_includes files, "lib/rubik/web/partial_presenters_panels.rb"
    assert_includes files, "lib/rubik/web/session_partial_history_routes.rb"
    assert_includes files, "lib/rubik/web/session_partial_panel_routes.rb"
    assert_includes files, "lib/rubik/web/session_partial_routes.rb"
    assert_includes files, "public/app.js"
    assert_includes files, "public/app.css"
    assert_includes files, "public/js/main.js"
    assert_includes files, "public/css/tokens.css"
    assert_includes files, "README.md"
    assert_includes files, "CHANGELOG.md"
    assert_includes files, "SECURITY.md"

    vendor_files = files.select { |path| path.start_with?("public/vendor/") }
    refute_empty vendor_files, "Expected public/vendor/* assets to be packaged"
    assert_includes vendor_files, "public/vendor/htmx.min.js"
    assert_includes vendor_files, "public/vendor/hx-sse.min.js"
    assert_includes vendor_files, "public/vendor/diff2html.min.js"
    assert_includes vendor_files, "public/vendor/diff2html.min.css"
    assert_includes vendor_files, "public/vendor/marked.min.js"
    assert_includes vendor_files, "public/vendor/highlight.min.js"
    assert_includes vendor_files, "public/vendor/github-dark.min.css"
    refute_includes vendor_files, "public/vendor/hx-csp.min.js"
  end

  def test_gemspec_files_only_include_regular_files
    @spec.files.each do |rel_path|
      full_path = File.expand_path("../#{rel_path}", __dir__)
      assert File.file?(full_path), "Expected #{rel_path} to be a regular file"
    end
  end

  def test_gemspec_bounds_rubik_dependency_below_next_minor
    rubik = @spec.dependencies.find { |dep| dep.name == "rubik" }
    refute_nil rubik, "Expected a rubik runtime dependency"

    assert_includes rubik.requirement.requirements.map(&:first), "~>",
                    "Expected rubik dependency to be upper-bounded (e.g. ~> 0.28.0)"
    assert rubik.requirement.satisfied_by?(Gem::Version.new("0.28.0"))
    refute rubik.requirement.satisfied_by?(Gem::Version.new("0.29.0"))
  end
end
