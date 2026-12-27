# frozen_string_literal: true

require "uri"
require_relative "collection"

module Paid
  module RspecImpact
    module Profile
      module_function

      # @spec TEST-SUITE-043
      def database_environment(database, env: ENV)
        credentials = %w[PGUSER PGPASSWORD].map do |key|
          URI.encode_www_form_component(env.fetch(key)).gsub("+", "%20")
        end.join(":")
        url = URI::Generic.build(scheme: "postgresql", userinfo: credentials, host: env.fetch("PGHOST"),
          port: Integer(env.fetch("PGPORT", "5432"), 10), path: "/#{database}").to_s
        { "DATABASE_URL" => url, "CABLE_DATABASE_URL" => url }
      end

      # @spec TEST-SUITE-043 TEST-SUITE-044
      def tool_versions
        %w[node yarn psql ast-grep].to_h do |tool|
          version, status = Open3.capture2e(tool, "--version")
          RspecImpact.check(status.success?, "tool_version_unavailable:#{tool}")
          [ tool, version.strip ]
        rescue Errno::ENOENT
          raise RspecImpact::Unavailable, "tool_version_unavailable:#{tool}"
        end
      end

      # @spec TEST-SUITE-044
      def compare(directory, root:)
        identity = RspecImpact.read_json(File.join(directory, "identity.json"))
        reports = %w[control collected].map { |leg| read_leg(File.join(directory, leg), seed: identity.fetch("seed"), root: root) }
        control, collected = reports
        map = RspecImpact.read_json(File.join(directory, "collected/map.json"))
        dependencies = map.fetch("spec_dependencies").values.flatten
        RspecImpact.check(dependencies.none? { |path| path.start_with?("vendor/bundle/") }, "dependency_cache_traced")
        reasons = []
        reasons << "reporter_mismatch" unless control.fetch(:examples) == collected.fetch(:examples)
        lost_lines = control.fetch(:covered_lines) - collected.fetch(:covered_lines)
        reasons << "application_coverage_lost" unless lost_lines.empty?
        export = RspecImpact.read_json(File.join(directory, "collected/export.json"))
        export_seconds = export.fetch("wall_seconds")
        RspecImpact.check(export_seconds.is_a?(Numeric) && export_seconds.finite? && export_seconds >= 0, "invalid_export_timing")
        overhead = collected.fetch(:wall) + export.fetch("wall_seconds") - control.fetch(:wall)
        { "comparable" => reasons.empty?, "reasons" => reasons,
          "control_wall_seconds" => control.fetch(:wall), "collected_wall_seconds" => collected.fetch(:wall),
          "export_seconds" => export.fetch("wall_seconds"), "collection_overhead_seconds" => reasons.empty? ? overhead : nil,
          "lost_application_lines" => lost_lines, "missed_failure_evidence" => "unknown",
          "missed_failing_file_fraction" => nil, "full_tia_acceptance" => false }
      rescue StandardError => error
        { "comparable" => false, "reasons" => [ "incomplete_evidence:#{error.class}" ],
          "evidence_reason" => error.is_a?(RspecImpact::Unavailable) ? error.message : "invalid_evidence",
          "collection_overhead_seconds" => nil, "missed_failure_evidence" => "unknown", "full_tia_acceptance" => false }
      end

      def read_leg(directory, seed:, root:)
        execution = RspecImpact.read_json(File.join(directory, "execution.json"))
        report = RspecImpact.read_json(File.join(directory, "report.json"))
        RspecImpact.check(report.fetch("seed") == seed, "seed_mismatch")
        examples = report.fetch("examples")
        summary = report.fetch("summary")
        wall = execution.fetch("wall_seconds")
        RspecImpact.check(execution.fetch("exit_code") == 0 && wall.is_a?(Numeric) && wall.finite? && wall.positive?, "failed_execution")
        ids = examples.map { |example| example.fetch("id") }
        RspecImpact.check(examples.any? && ids.uniq.size == ids.size && summary.fetch("example_count") == examples.size &&
          summary.fetch("failure_count").zero? && summary.fetch("errors_outside_of_examples_count").zero? &&
          examples.all? { |example| %w[passed pending].include?(example.fetch("status")) } &&
          summary.fetch("pending_count") == examples.count { |example| example.fetch("status") == "pending" }, "incomplete_report")
        identities = examples.map { |example| [ example.fetch("id"), example.fetch("file_path"), example.fetch("status") ] }.sort
        events = File.readlines(File.join(directory, "events.jsonl")).map { |line| JSON.parse(line) }
        event_examples = events.select { |event| event.fetch("event") == "example" }
          .map { |event| [ event.fetch("id"), event.fetch("file"), event.fetch("status") ] }.sort
        starts = events.select { |event| event.fetch("event") == "start" }
        summaries = events.select { |event| event.fetch("event") == "summary" }
        RspecImpact.check(starts.one? && starts.first.fetch("expected_examples") == examples.size && summaries.one? &&
          summaries.first.fetch("examples") == examples.size && summaries.first.fetch("outside_errors").zero? &&
          summaries.first.fetch("failures").zero? && summaries.first.fetch("pending") == summary.fetch("pending_count") &&
          events.first.fetch("event") == "start" && events.last.fetch("event") == "close" &&
          event_examples == identities, "incomplete_events")
        coverage = RspecImpact.read_json(File.join(directory, "coverage/.resultset.json"))
        RspecImpact.check(coverage.size == 1, "ambiguous_coverage")
        prefixes = %w[app lib].map { |directory| File.join(File.expand_path(root), directory, "") }
        covered_lines = coverage.values.first.fetch("coverage").flat_map do |path, data|
          path = File.expand_path(path, root)
          next [] unless prefixes.any? { |prefix| path.start_with?(prefix) }

          lines = data.is_a?(Hash) ? data.fetch("lines") : data
          lines.each_index.filter_map { |index| [ path, index + 1 ] if lines[index].is_a?(Numeric) && lines[index].positive? }
        end
        RspecImpact.check(covered_lines.any?, "missing_application_coverage")
        { examples: identities, wall: wall, covered_lines: covered_lines }
      end
    end
  end
end
