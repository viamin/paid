# frozen_string_literal: true

require "csv"
require "json"
require "shellwords"
require "tempfile"

module Knowledge
  module Collectors
    class ChurnHotspotCollector < BaseCollector
      COLLECTOR_TIMEOUT = 120 # seconds
      GIT_LOG_FORMAT = "--%h--%ad--%aN%n"
      FILES_PER_PAGE = 500

      def collect
        ranked_entries.each_with_index.map { |entry, index| build_artifact(entry, index + 1) }
      end

      # Every call recomputes the full ranking (cheap relative to storage:
      # bounded by COLLECTOR_TIMEOUT per tool) so a single perform only ever
      # stores a bounded page of files, keeping a huge repository's churn
      # collection within the job's perform_timeout.
      # @spec KNOWLEDGE-014
      def collect_page(cursor: nil)
        each_page(cursor: cursor)
      end

      # @spec KNOWLEDGE-014
      def each_page(cursor: nil)
        ranked = ranked_entries
        # A cursor file missing from the freshly recomputed ranking (renamed,
        # deleted, or re-sorted since the prior page) resumes from the start
        # rather than skipping entries — store_artifact is idempotent, so a
        # few re-stored files cost less than silently dropping one.
        start_index = cursor ? (ranked.index { |entry| entry[:file] == cursor }&.+(1) || 0) : 0
        page = ranked[start_index, FILES_PER_PAGE] || []
        return [ [], nil ] if page.empty?

        next_cursor = ranked[start_index + FILES_PER_PAGE] ? page.last[:file] : nil
        artifacts = page.each_with_index.map { |entry, index| build_artifact(entry, start_index + index + 1) }
        [ artifacts, next_cursor ]
      end

      def collector_type
        "churn_hotspot"
      end

      def tool_version
        version_output = run_command("ruby-maat", "--version")
        version_output.strip.presence
      rescue => e
        raise unless command_unavailable?(e)
        nil
      end

      private

      # Returns true when the error indicates the command binary is not
      # installed or not found, as opposed to an infrastructure failure
      # (container not provisioned, Docker exec error, etc.) that should
      # propagate as a failed run.
      def command_unavailable?(error)
        case error
        when Errno::ENOENT
          true
        when RuntimeError
          return false if error.is_a?(Timeout::Error)
          true
        when Knowledge::ContainerizedRunner::ContainerError
          error.message.match?(/\ACommand failed \(exit \d+\)/)
        else
          false
        end
      end

      # Uses `command -v` (a POSIX shell builtin) instead of `which` to
      # avoid a hard dependency on the `which` binary, which may not be
      # present in minimal container images.
      def maat_available?
        run_command("sh", "-c", "command -v ruby-maat")
        true
      rescue => e
        raise unless command_unavailable?(e)
        false
      end

      def run_revisions(repo_path)
        if containerized?
          run_containerized_revisions(repo_path)
        else
          run_host_revisions(repo_path)
        end
      end

      # In containerized mode, write the git log to a container-local temp
      # file via shell redirect so ruby-maat can read it without crossing
      # the host/container boundary.  Rescues git log failures to match
      # the host-mode behavior (returns [] so complexity-only artifacts
      # can still be produced).
      def run_containerized_revisions(repo_path)
        container_log_path = "/tmp/maat_log.log"

        begin
          run_command(
            "sh", "-c",
            "git -C #{Shellwords.shellescape(repo_path)} log --all --numstat " \
            "--date=short '--pretty=format:#{GIT_LOG_FORMAT}' " \
            "--no-renames > #{container_log_path}",
            timeout: COLLECTOR_TIMEOUT
          )
        rescue StandardError => e
          Rails.logger.warn(
            message: "knowledge.churn_hotspot_collector.git_log_failed",
            project_id: project.id,
            error: e.message
          )
          return []
        end

        output = run_command(
          "ruby-maat", "-c", "git2", "-l", container_log_path,
          "-a", "revisions", "-n", "1",
          timeout: COLLECTOR_TIMEOUT
        )
        parse_csv(output)
      end

      # In host mode, use a Tempfile visible to both git and ruby-maat
      # since they run in the same filesystem.
      def run_host_revisions(repo_path)
        Tempfile.create([ "maat_log", ".log" ]) do |f|
          begin
            write_git_log_file(repo_path, f)
          rescue StandardError => e
            Rails.logger.warn(
              message: "knowledge.churn_hotspot_collector.git_log_failed",
              project_id: project.id,
              error: e.message
            )
            return []
          end

          return [] if f.size.zero?

          output = run_command(
            "ruby-maat", "-c", "git2", "-l", f.path, "-a", "revisions", "-n", "1",
            timeout: COLLECTOR_TIMEOUT
          )
          parse_csv(output)
        end
      end

      def run_complexity(repo_path)
        output = run_command(
          "scc", "--by-file", "--format", "json", repo_path,
          timeout: COLLECTOR_TIMEOUT
        )
        parse_scc_complexity(output, repo_path)
      end

      # Writes git log output to the given file. Uses run_command so that
      # container execution mode and timeout / process cleanup behavior are
      # consistent with other collectors.
      def write_git_log_file(repo_path, output_file)
        output = run_command(
          "git", "-C", repo_path, "log", "--all", "--numstat",
          "--date=short", "--pretty=format:#{GIT_LOG_FORMAT}", "--no-renames",
          timeout: COLLECTOR_TIMEOUT
        )
        return if output.blank?

        output_file.write(output)
        output_file.flush
      end

      def parse_csv(output)
        return [] if output.blank?

        rows = CSV.parse(output, headers: true)
        rows.map(&:to_h)
      rescue CSV::MalformedCSVError => e
        Rails.logger.warn(
          message: "knowledge.churn_hotspot_collector.malformed_csv",
          project_id: project.id,
          error: e.message,
          output_snippet: output.to_s.first(200)
        )
        []
      end

      def parse_scc_complexity(output, repo_path)
        return [] if output.blank?

        data = JSON.parse(output)
        return [] unless data.is_a?(Array)

        prefix = repo_path.end_with?("/") ? repo_path : "#{repo_path}/"

        data.flat_map do |language_entry|
          (language_entry["Files"] || []).filter_map do |file_entry|
            location = file_entry["Location"]
            next unless location&.start_with?(prefix)

            entity = location.delete_prefix(prefix)
            complexity = file_entry["Complexity"] || 0
            next if complexity <= 0

            { "entity" => entity, "complexity" => complexity.to_s }
          end
        end
      rescue JSON::ParserError => e
        Rails.logger.warn(
          message: "knowledge.churn_hotspot_collector.malformed_scc_json",
          project_id: project.id,
          error: e.message,
          output_snippet: output.to_s.first(200)
        )
        []
      end

      def ranked_entries
        skip!("ruby-maat binary not found") unless maat_available?

        repo_path = resolve_repo_path
        skip!("repository path not available") unless repo_path

        revisions = run_revisions(repo_path)
        complexity_data = run_complexity(repo_path)

        return [] if revisions.empty? && complexity_data.empty?

        revision_map = build_revision_map(revisions)
        complexity_map = build_complexity_map(complexity_data)

        all_files = (revision_map.keys + complexity_map.keys).uniq
        rank_files(all_files, revision_map, complexity_map)
      end

      def build_revision_map(revisions)
        revisions.each_with_object({}) do |row, map|
          entity = row["entity"]
          next unless entity

          map[entity] = (row["n-revs"] || row["revisions"] || "0").to_i
        end
      end

      def build_complexity_map(complexity_data)
        complexity_data.each_with_object({}) do |row, map|
          entity = row["entity"] || row["module"]
          next unless entity

          map[entity] = (row["code"] || row["complexity"] || "0").to_i
        end
      end

      def rank_files(files, revision_map, complexity_map)
        files.map do |file|
          revs = revision_map.fetch(file, 0)
          complexity = complexity_map.fetch(file, 0)
          { file: file, revisions: revs, complexity: complexity, score: revs * complexity }
        end.sort_by { |e| [ -e[:score], -e[:revisions], -e[:complexity], e[:file] ] }
      end

      def build_artifact(entry, rank)
        file = entry[:file]
        revisions = entry[:revisions]
        complexity = entry[:complexity]

        {
          artifact_type: "churn_hotspot",
          scope_path: file,
          identifier: file,
          content: build_content(file, revisions, complexity),
          metadata: { revisions: revisions, complexity: complexity, rank: rank },
          chunks: [
            {
              chunk_type: "summary",
              sequence: 0,
              content: build_chunk_text(file, revisions, complexity, rank),
              scope_tags: [ "churn", "hotspot" ]
            }
          ]
        }
      end

      def build_content(file, revisions, complexity)
        traits = []
        traits << "#{revisions} revisions" if revisions > 0
        traits << "complexity score #{complexity}" if complexity > 0

        if traits.empty?
          "Churn hotspot: #{file} — no significant churn or complexity detected."
        else
          "Churn hotspot: #{file} — #{traits.join(', ')}"
        end
      end

      def build_chunk_text(file, revisions, complexity, rank)
        traits = []
        traits << "#{revisions} revisions" if revisions > 0
        traits << "complexity #{complexity}" if complexity > 0

        if revisions > 0 && complexity > 0
          "#{file} has high churn and complexity (#{traits.join(', ')}, rank ##{rank}). " \
            "Changes here need careful review."
        elsif revisions > 0
          "#{file} is a high-churn file (#{traits.join(', ')}, rank ##{rank}). " \
            "Changes here need careful review."
        elsif complexity > 0
          "#{file} is a complexity hotspot (#{traits.join(', ')}, rank ##{rank}). " \
            "Changes here need careful review."
        else
          "#{file} (rank ##{rank}): no significant churn or complexity detected."
        end
      end
    end
  end
end
