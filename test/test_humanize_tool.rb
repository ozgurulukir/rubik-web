# frozen_string_literal: true

require_relative "test_helper"

# Regression coverage for CodeQL rb/polynomial-redos: camelCase -> snake_case
# conversion of the untrusted tool name must be a linear scan, not the old
# chained regex gsubs whose ambiguous quantifiers backtrack polynomially on
# long adversarial inputs.
class TestHumanizeTool < Minitest::Test
  TimelinePresenter = Rubik::Web::PartialPresenters::Timeline

  def test_snake_case_handles_camel_case_and_acronyms
    assert_equal "read_file", TimelinePresenter.snake_case_tool_name("readFile")
    assert_equal "read_file", TimelinePresenter.snake_case_tool_name("ReadFile")
    assert_equal "xml_http_request", TimelinePresenter.snake_case_tool_name("XMLHttpRequest")
    assert_equal "https_connection", TimelinePresenter.snake_case_tool_name("HTTPSConnection")
    assert_equal "io_error", TimelinePresenter.snake_case_tool_name("IOError")
    assert_equal "a_bc", TimelinePresenter.snake_case_tool_name("ABc")
    assert_equal "abc", TimelinePresenter.snake_case_tool_name("ABC")
    assert_equal "a1_b2_c", TimelinePresenter.snake_case_tool_name("a1B2C")
  end

  def test_snake_case_preserves_snake_hyphens_and_edge_cases
    assert_equal "read_file", TimelinePresenter.snake_case_tool_name("read_file")
    assert_equal "read_file", TimelinePresenter.snake_case_tool_name("read-file")
    assert_equal "already_snake_case", TimelinePresenter.snake_case_tool_name("already_snake-case")
    assert_equal "", TimelinePresenter.snake_case_tool_name("")
    assert_equal "a", TimelinePresenter.snake_case_tool_name("A")
  end

  def test_humanize_tool_matches_verbs_on_normalized_names
    label, target = TimelinePresenter.humanize_tool("readFile", { "path" => "lib/app.rb" })
    assert_equal "Reading", label
    assert_equal "app.rb", target

    label, = TimelinePresenter.humanize_tool("read-file", nil)
    assert_equal "Reading", label

    # Acronym boundary inside a longer name still normalizes to read_http_file.
    label, = TimelinePresenter.humanize_tool("readHTTPFile", nil)
    assert_equal "Reading", label

    # xml_http_request matches the http verb, so the label is Fetching.
    label, target = TimelinePresenter.humanize_tool("XMLHttpRequest", nil)
    assert_equal "Fetching", label
    assert_equal "", target
  end

  def test_snake_case_is_linear_on_long_adversarial_strings
    acronym_run = "#{'A' * 100_000}b"
    alternating = "aA" * 50_000

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    acronym_result = TimelinePresenter.snake_case_tool_name(acronym_run)
    alternating_result = TimelinePresenter.snake_case_tool_name(alternating)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 5.0, "snake_case_tool_name must not backtrack on adversarial input"
    assert_equal("#{'a' * 99_999}_ab", acronym_result)
    assert_equal("a_a" * 50_000, alternating_result)
  end

  def test_humanize_tool_is_linear_on_long_adversarial_names
    adversarial = "read#{'A' * 100_000}b"

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    label, = TimelinePresenter.humanize_tool(adversarial, nil)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 5.0, "humanize_tool must not backtrack on adversarial input"
    assert_equal "Reading", label
  end

  def test_timeline_presenter_does_not_apply_redos_prone_regex_to_tool_name
    source = File.read(File.expand_path("../lib/rubik/web/partial_presenters_timeline.rb", __dir__))

    refute_includes source, "([A-Z]+)([A-Z][a-z])"
    refute_includes source, "gsub(/([a-z0-9])([A-Z])/"
  end
end
