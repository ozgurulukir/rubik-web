# frozen_string_literal: true

require "rubik"

module Rubik
  module Web
    # Filesystem confinement, discovery, and descriptor-safe access for
    # persisted session transcripts. Included by HistoryService, which
    # supplies +effective_root_dir+ and +persisted_session_base_dirs+.
    module HistoryStore
      ID_PATTERN = /\A[a-zA-Z0-9_-]+\z/
      FD_DIR = (File.directory?("/proc/self/fd") ? "/proc/self/fd" : "/dev/fd").freeze

      private

      # Ordered by base directory precedence: the first confined candidate for
      # an id wins, matching read and delete precedence.
      def persisted_candidates(max_bytes: nil)
        base_dirs = persisted_session_base_dirs
        return [] if base_dirs.empty?

        base_dirs.flat_map do |dir|
          next [] unless File.directory?(dir)

          Dir.glob(File.join(dir, "*.jsonl")).filter_map do |file|
            id = File.basename(file, ".jsonl")
            next unless ID_PATTERN.match?(id)
            next unless File.file?(file)
            next if max_bytes && Rubik::Session::Manager.session_file_size(file) > max_bytes

            [id, file]
          end
        end
      end

      def persisted_sessions
        base_dirs = persisted_session_base_dirs
        by_id = {}
        persisted_candidates(max_bytes: TranscriptReader::MAX_FILE_BYTES).each do |id, file|
          next if by_id.key?(id)

          meta = parse_confined_session(file, base_dirs)
          by_id[id] = meta if meta
        end
        by_id.values
      end

      def find_persisted_file(id)
        base_dirs = persisted_session_base_dirs
        persisted_candidates.each do |candidate_id, file|
          return file if candidate_id == id && confined?(file, base_dirs)
        end
        nil
      end

      # All confined candidate paths for an id, so deletion removes duplicates
      # across base directories instead of resurrecting the first-wins file.
      def persisted_candidate_files(id)
        base_dirs = persisted_session_base_dirs
        return [] if base_dirs.empty?

        base_dirs.filter_map do |dir|
          candidate = File.join(dir, "#{id}.jsonl")
          candidate if File.file?(candidate) && confined?(candidate, base_dirs)
        end
      end

      # Resolves metadata through the already-open descriptor's /proc path so
      # a symlink swapped after the confinement check cannot redirect parsing.
      def parse_confined_session(file, base_dirs)
        opened = open_confined_file(file, base_dirs)
        return nil unless opened

        io, = opened
        begin
          meta = Rubik::Session::Manager.parse_session_file("#{FD_DIR}/#{io.fileno}", :project)
          meta&.merge(id: File.basename(file, ".jsonl"), name: File.basename(file), path: file)
        ensure
          io.close
        end
      rescue SystemCallError
        nil
      end

      # A symlinked sessions directory (or an ancestor symlink) must not
      # escape its lexical parent, the workspace root, or the storage root it
      # belongs to. Symlinks above the anchor (e.g. /tmp -> /private/tmp) are
      # tolerated by resolving the anchor itself.
      def confined_base_dir?(dir, root, storage_root = nil)
        lexical = File.expand_path(dir.to_s)
        return false unless File.directory?(lexical)

        real_dir = File.realpath(lexical)
        anchors = [File.expand_path(root.to_s), storage_root && File.expand_path(storage_root.to_s)].compact.uniq
        anchor = anchors.select { |a| lexical == a || lexical.start_with?("#{a}#{File::SEPARATOR}") }.max_by(&:length)
        return real_dir == lexical unless anchor

        expected = File.join(File.realpath(anchor), lexical.delete_prefix(anchor))
        real_dir == expected
      rescue SystemCallError
        false
      end

      # Confines persisted transcripts to their session directories after
      # resolving symlinks (#49): a lexical expand_path prefix check does
      # not stop a symlinked file (or directory) inside the sessions dir
      # from pointing outside the workspace, so the realpath of both the
      # candidate and the base dir must agree. Missing files and realpath
      # failures fail closed instead of raising.
      def confined?(path, base_dirs)
        return false if path.nil? || path.to_s.empty? || Array(base_dirs).empty?

        real_file = File.realpath(path.to_s)
        return false unless File.file?(real_file)

        Array(base_dirs).any? { |dir| within_real_dir?(real_file, dir) }
      rescue SystemCallError
        false
      end

      def within_real_dir?(real_file, dir)
        return false if dir.nil? || dir.to_s.empty?

        real_dir = File.realpath(dir.to_s)
        real_file.start_with?("#{real_dir}#{File::SEPARATOR}")
      rescue SystemCallError
        false
      end

      # Re-confines on the opened descriptor (not the lexical path) so a
      # symlink swapped between lookup and open cannot redirect reads or
      # the subsequent unlink outside the sessions directory. NONBLOCK keeps
      # a FIFO from blocking the open; the descriptor's fstat then rejects it.
      def open_confined_file(path, base_dirs)
        return nil if path.nil? || !File.file?(path) || Array(base_dirs).empty?

        io = File.open(path, File::RDONLY | File::NONBLOCK) # rubocop:disable Style/FileOpen -- IO ownership transfers to caller
        real_target = File.realpath("#{FD_DIR}/#{io.fileno}")
        unless io.stat.file? && real_target && Array(base_dirs).any? { |dir| within_real_dir?(real_target, dir) }
          io.close
          return nil
        end
        [io, real_target]
      rescue SystemCallError
        io&.close
        nil
      end
    end
  end
end
