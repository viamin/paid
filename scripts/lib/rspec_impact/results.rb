# frozen_string_literal: true

require_relative "execution"

module Paid
  module RspecImpact
    module_function

    def load_execution_evidence(directory)
      paths = Dir.glob(File.join(directory, "**/rspec-impact-execution-*.json")).sort
      expected = SHARDS.times.map { |index| "rspec-impact-execution-#{index}.json" }
      check(paths.map { |path| File.basename(path) }.sort == expected, "execution_receipts_incomplete")
      receipts = paths.map do |path|
        record = read_json(path)
        index = File.basename(path).delete_prefix("rspec-impact-execution-").delete_suffix(".json").to_i
        check(record.is_a?(Hash) && record["index"] == index, "execution_receipt_mismatch")
        record
      end
      paths = Dir.glob(File.join(directory, "**/rspec-shard-*.json"))
      names = paths.map { |path| File.basename(path) }
      check(paths.size <= SHARDS && names.uniq == names && names.all? { |name| name.match?(/\Arspec-shard-[0-4]\.json\z/) }, "execution_reports_incomplete")
      reports = paths.to_h do |path|
        index = File.basename(path).delete_prefix("rspec-shard-").delete_suffix(".json").to_i
        [ index, read_bytes(path) ]
      end
      [ receipts, reports ]
    end

    # Plan bytes are verified at load; process_success comes from job outcomes.
    # @spec TEST-SUITE-048
    def verify_execution(root:, plan:, context:, receipts:, reports:, expected_scope:, digest:, process_success:)
      check(process_success == true, "shard_process_unverified")
      check(%w[full selected].include?(expected_scope), "execution_scope_mismatch")
      check(context.is_a?(Hash) && context["candidate_sha"].is_a?(String) && context["candidate_sha"].match?(/\A[0-9a-f]{40}\z/) &&
        %w[run_id attempt].all? { |key| context[key].is_a?(String) && context[key].match?(/\A[1-9][0-9]{0,19}\z/) }, "candidate_context_mismatch")
      check(receipts.is_a?(Array) && receipts.size == SHARDS && receipts.all? { |record| record.is_a?(Hash) && record["index"].is_a?(Integer) }, "execution_receipts_incomplete")
      check(receipts.map { |record| record["index"] }.sort == (0...SHARDS).to_a, "execution_receipts_incomplete")
      check(reports.is_a?(Hash) && reports.keys.all? { |index| index.is_a?(Integer) }, "execution_reports_incomplete")
      authorization = execution(root:, count: SHARDS, index: 0, plan:, context:)
      check(authorization.fetch("scope") == expected_scope, "execution_scope_mismatch")
      check(digest.is_a?(String) && digest.match?(/\A[0-9a-f]{64}\z/), "plan_digest_mismatch") if expected_scope == "selected"

      partitions = RspecShards.partition(root:, count: SHARDS)
      partitions.map! { |files| files & plan.fetch("spec_files") } if expected_scope == "selected"
      coverage_indices = partitions.each_index.reject { |index| partitions[index].empty? }
      check(reports.keys.sort == coverage_indices, "execution_reports_incomplete")
      pending_count = 0
      ids = receipts.flat_map do |receipt|
        index = receipt.fetch("index")
        files = partitions.fetch(index)
        check(receipt["format_version"] == 1 && receipt["count"] == SHARDS && receipt["scope"] == expected_scope &&
          receipt["context"].is_a?(Hash) && context.all? { |key, value| receipt["context"][key] == value } &&
          receipt["spec_files"] == files && receipt["pid"].is_a?(Integer) && receipt["pid"].positive?, "execution_receipt_mismatch")
        check(receipt["plan_sha256"] == digest, "plan_digest_mismatch") if expected_scope == "selected"
        if files.empty?
          check(expected_scope == "selected" && receipt["status"] == "empty" && receipt["exit_status"] == 0 &&
            (!receipt.key?("executed_spec_files") || receipt["executed_spec_files"] == []), "execution_receipt_mismatch")
          []
        else
          check(receipt["status"] == "reported" && receipt["executed_spec_files"] == files, "execution_receipt_mismatch")
          rows = execution_report_rows(reports.fetch(index), receipt)
          pending_count += rows.count { |row| row["status"] == "pending" }
          rows.map { |row| row.fetch("id") }
        end
      end
      check(ids.uniq.size == ids.size, "duplicate_execution_examples")
      { "scope" => expected_scope, "context" => context, "example_count" => ids.size,
        "passed_example_count" => ids.size - pending_count, "pending_count" => pending_count,
        "coverage_indices" => coverage_indices, "full_rspec_execution_complete" => expected_scope == "full",
        "missed_failure_evidence" => "unknown" }
    end

    def execution_report_rows(bytes, receipt)
      check(bytes.is_a?(String) && bytes.bytesize.between?(1, LIMIT) &&
        Digest::SHA256.hexdigest(bytes) == receipt["report_sha256"], "execution_report_digest_mismatch")
      report = JSON.parse(bytes)
      check(report.is_a?(Hash) && report["examples"].is_a?(Array) && report["summary"].is_a?(Hash), "execution_report_invalid")
      rows = report.fetch("examples")
      summary = report.fetch("summary")
      check(rows.all? { |row| row.is_a?(Hash) && row["id"].is_a?(String) && !row["id"].empty? && %w[passed pending].include?(row["status"]) } &&
        summary["example_count"] == rows.size && summary["failure_count"] == 0 && summary["errors_outside_of_examples_count"] == 0 &&
        summary["pending_count"] == rows.count { |row| row["status"] == "pending" }, "execution_report_invalid")
      rows
    rescue JSON::ParserError
      raise Unavailable, "execution_report_invalid"
    end
  end
end
