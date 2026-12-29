# frozen_string_literal: true

require "rubik"
require_relative "web/version"
require_relative "web/content_security_policy"

module Rubik
  module Web
    class Error < Rubik::Error; end
  end
end

require_relative "web/broadcaster"
require_relative "web/approval_broker"
require_relative "web/web_dialog"
require_relative "web/payload_sanitizer"
require_relative "web/subagent_tracker"
require_relative "web/subagent_notice_router"
require_relative "web/session_events"
require_relative "web/session_bang_commands"
require_relative "web/session_loop_notices"
require_relative "web/session_turn_execution"
require_relative "web/session_context_window"
require_relative "web/session_turns"
require_relative "web/tool_policy"
require_relative "web/session"
require_relative "web/buffer_service"
require_relative "web/quality_action_service"
require_relative "web/transcript_reader"
require_relative "web/history_service"
require_relative "web/model_service"
require_relative "web/diagnostics_service"
require_relative "web/headless_commands"
require_relative "web/session_manager"
require_relative "web/view_renderer"
require_relative "web/partial_presenters"
require_relative "web/partial_presenters_sessions"
require_relative "web/partial_presenters_subagents"
require_relative "web/partial_presenters_panels"
require_relative "web/partial_presenters_timeline"
require_relative "web/session_partial_history_routes"
require_relative "web/session_partial_panel_routes"
require_relative "web/session_partial_timeline_routes"
require_relative "web/session_partial_routes"
require_relative "web/session_resource_routes"
require_relative "web/session_routes"
require_relative "web/app"
require_relative "web/browser_auth"
require_relative "web/server"
