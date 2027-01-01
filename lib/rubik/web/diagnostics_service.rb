# frozen_string_literal: true

module Rubik
  module Web
    # Read-only, sanitized views over a session's background tasks and kernel
    # dmesg ring. Never mutates runtime state or exposes secrets.
    class DiagnosticsService
      DEFAULT_DMESG_LIMIT = 50
      MAX_DMESG_LIMIT = 200
      LOG_TAIL_LINES = 10

      def initialize(session)
        @session = session
      end

      def tasks
        manager = @session.task_manager
        entries = manager ? manager.list.map { |task| task_payload(manager, task) } : []
        PayloadSanitizer.sanitize(tasks: entries).merge(session_id: @session.id)
      end

      def dmesg(limit: nil)
        ring = @session.dmesg
        entries = ring ? ring.tail(resolve_limit(limit)).map { |record| record_payload(record) } : []
        PayloadSanitizer.sanitize(entries: entries).merge(session_id: @session.id)
      end

      private

      def resolve_limit(limit)
        parsed = Integer(limit, exception: false) unless limit.is_a?(Array) || limit.is_a?(Hash)
        return DEFAULT_DMESG_LIMIT if parsed.nil? || parsed <= 0

        [parsed, MAX_DMESG_LIMIT].min
      end

      def task_payload(manager, task)
        task.to_h.merge(logs: manager.logs(task.id, tail: LOG_TAIL_LINES))
      end

      def record_payload(record)
        {
          seq: record.seq,
          uptime: record.uptime,
          subsystem: record.subsystem,
          level: record.level,
          facility_id: record.facility_id,
          message: record.message,
          data: record.data
        }
      end
    end
  end
end
