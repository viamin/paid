# frozen_string_literal: true

require_relative "execution"
require_relative "metrics"

module Paid
  module RspecImpact
    RESULTS_IMPLEMENTATION_SHA256 = Digest::SHA256.file(__FILE__).hexdigest.freeze
    ZERO_EXAMPLE_SPEC_FILES = %w[
      spec/services/runners/test_agent_adhoc_smoke_spec.rb
      spec/services/runners/test_agent_local_smoke_spec.rb
    ].freeze
    MAX_OBSERVED_IDS = 100
    MAX_OBSERVED_ID_BYTES = 1024
    module_function

    def load_execution_evidence(directory, count: SHARDS)
      check(count.is_a?(Integer) && count.between?(1, SHARDS), "invalid_shard_count")
      paths = Dir.glob(File.join(directory, "**/rspec-impact-execution-*.json")).sort
      expected = count.times.map { |index| "rspec-impact-execution-#{index}.json" }
      check(paths.map { |path| File.basename(path) }.sort == expected, "execution_receipts_incomplete")
      receipts = paths.map do |path|
        record = read_json(path)
        index = File.basename(path).delete_prefix("rspec-impact-execution-").delete_suffix(".json").to_i
        check(record.is_a?(Hash) && record["index"] == index, "execution_receipt_mismatch")
        record
      end
      paths = Dir.glob(File.join(directory, "**/rspec-shard-*.json"))
      names = paths.map { |path| File.basename(path) }
      allowed = count.times.map { |index| "rspec-shard-#{index}.json" }
      check(paths.size <= count && names.uniq == names && (names - allowed).empty?, "execution_reports_incomplete")
      reports = paths.to_h do |path|
        index = File.basename(path).delete_prefix("rspec-shard-").delete_suffix(".json").to_i
        [ index, read_bytes(path) ]
      end
      [ receipts, reports ]
    end

    # Plan bytes are verified at load; process_success comes from job outcomes.
    # @spec TEST-SUITE-048
    def verify_execution(root:, plan:, context:, receipts:, reports:, expected_scope:, digest:, process_success:, count: SHARDS)
      authorization = execution(root:, count:, index: 0, plan:, context:)
      check(authorization.fetch("scope") == expected_scope, "execution_scope_mismatch")
      partitions = RspecShards.partition(root:, count:)
      partitions.map! { |files| files & plan.fetch("spec_files") } if expected_scope == "selected"
      verify_execution_evidence(partitions:, context:, receipts:, reports:, expected_scope:, digest:, process_success:, count:,
        zero_example_files: ZERO_EXAMPLE_SPEC_FILES)
    end

    # The caller authenticates provider context and candidate inventory before
    # supplying partitions. Native CI and hosted collection share receipt checks.
    # @spec TEST-SUITE-048 @spec HOSTED-CI-EVIDENCE-005
    def verify_execution_evidence(partitions:, context:, receipts:, reports:, expected_scope:, digest:, process_success:,
      count: SHARDS, zero_example_files: [])
      check(process_success == true, "shard_process_unverified")
      execution_evidence(partitions:, context:, receipts:, reports:, expected_scope:, digest:, count:, zero_example_files:, allow_failures: false)
    end

    # Observations retain original failure/pending identities but never grant
    # the successful-process authority required by native CI verification.
    # @spec HOSTED-CI-EVIDENCE-006
    def observe_execution_evidence(partitions:, context:, receipts:, reports:, expected_scope:, digest:,
      count: SHARDS, zero_example_files: [])
      execution_evidence(partitions:, context:, receipts:, reports:, expected_scope:, digest:, count:, zero_example_files:, allow_failures: true)
    end

    def execution_evidence(partitions:, context:, receipts:, reports:, expected_scope:, digest:, count:, zero_example_files:, allow_failures:)
      check(%w[full selected].include?(expected_scope), "execution_scope_mismatch")
      check(count.is_a?(Integer) && count.between?(1, SHARDS) && (expected_scope != "full" || count == SHARDS), "invalid_shard_count")
      check(context.is_a?(Hash) && context["candidate_sha"].is_a?(String) && context["candidate_sha"].match?(/\A[0-9a-f]{40}\z/) &&
        %w[run_id attempt].all? { |key| context[key].is_a?(String) && context[key].match?(/\A[1-9][0-9]{0,19}\z/) }, "candidate_context_mismatch")
      check(receipts.is_a?(Array) && receipts.size == count && receipts.all? { |record| record.is_a?(Hash) && record["index"].is_a?(Integer) }, "execution_receipts_incomplete")
      check(receipts.map { |record| record["index"] }.sort == (0...count).to_a, "execution_receipts_incomplete")
      check(reports.is_a?(Hash) && reports.keys.all? { |index| index.is_a?(Integer) }, "execution_reports_incomplete")
      verify_plan_digest = expected_scope == "selected" || !digest.nil?
      check(digest.is_a?(String) && digest.match?(/\A[0-9a-f]{64}\z/), "plan_digest_mismatch") if verify_plan_digest
      check(partitions.is_a?(Array) && partitions.size == count &&
        partitions.all? { |files| files.is_a?(Array) && files.all? { |path| path.is_a?(String) } && files == files.sort },
        "execution_partitions_invalid")
      inventory = partitions.flatten
      check(inventory.uniq.size == inventory.size && zero_example_files.is_a?(Array) &&
        zero_example_files.all? { |path| path.is_a?(String) }, "execution_partitions_invalid")
      begin
        RspecShards.partition_inventory(inventory: inventory.to_h { |path| [ path, 0 ] }, count: 1)
      rescue ArgumentError
        raise Unavailable, "execution_partitions_invalid"
      end
      coverage_indices = partitions.each_index.reject { |index| partitions[index].empty? }
      check(reports.keys.sort == coverage_indices, "execution_reports_incomplete")
      pending_count = 0
      zero_example_spec_files = []
      pending_ids = []
      failed_ids = []
      uncovered_files = []
      outside_errors = 0
      ids = receipts.flat_map do |receipt|
        index = receipt.fetch("index")
        files = partitions.fetch(index)
        check(receipt["format_version"] == 1 && receipt["count"] == count && receipt["scope"] == expected_scope &&
          receipt["context"].is_a?(Hash) && context.all? { |key, value| receipt["context"][key] == value } &&
          receipt["spec_files"] == files && receipt["pid"].is_a?(Integer) && receipt["pid"].positive?, "execution_receipt_mismatch")
        check(receipt["plan_sha256"] == digest, "plan_digest_mismatch") if verify_plan_digest
        if files.empty?
          check(expected_scope == "selected" && receipt["status"] == "empty" && receipt["exit_status"] == 0 &&
            (!receipt.key?("executed_spec_files") || receipt["executed_spec_files"] == []), "execution_receipt_mismatch")
          []
        else
          check(receipt["status"] == "reported" && receipt["executed_spec_files"] == files, "execution_receipt_mismatch")
          report = execution_report(reports.fetch(index), receipt, allow_failures:)
          rows = report.fetch("examples")
          executed_files = rows.map do |row|
            match = /\A(?:\.\/)?(spec\/[^\[\]]+_spec\.rb)\[\d+(?::\d+)*\]\z/.match(row.fetch("id"))
            check(match && files.include?(match[1]), "execution_example_coverage_mismatch")
            match[1]
          end
          unreported = files - executed_files.uniq
          uncovered = unreported - zero_example_files
          check(uncovered.empty?, "execution_file_coverage_incomplete") unless allow_failures
          uncovered_files.concat(uncovered)
          zero_example_spec_files.concat(unreported & zero_example_files)
          pending_count += rows.count { |row| row["status"] == "pending" }
          pending_ids.concat(rows.select { |row| row["status"] == "pending" }.map { |row| row.fetch("id") })
          failed_ids.concat(rows.select { |row| row["status"] == "failed" }.map { |row| row.fetch("id") })
          outside_errors += report.fetch("summary").fetch("errors_outside_of_examples_count")
          rows.map { |row| row.fetch("id") }
        end
      end
      check(ids.uniq.size == ids.size, "duplicate_execution_examples")
      pending_sample = observed_id_sample(pending_ids)
      failed_sample = observed_id_sample(failed_ids)
      uncovered_sample = observed_id_sample(uncovered_files)
      { "scope" => expected_scope, "context" => context, "shard_count" => count, "example_count" => ids.size,
        "passed_example_count" => ids.size - pending_count - failed_ids.size, "pending_count" => pending_count,
        "failed_example_count" => failed_ids.size, "errors_outside_of_examples_count" => outside_errors,
        "pending_example_ids" => pending_sample, "pending_example_ids_truncated" => pending_sample.size != pending_ids.size,
        "failed_example_ids" => failed_sample, "failed_example_ids_truncated" => failed_sample.size != failed_ids.size,
        "zero_example_spec_files" => zero_example_spec_files.sort,
        "unreported_spec_files" => uncovered_sample, "unreported_file_count" => uncovered_files.size,
        "unreported_spec_files_truncated" => uncovered_sample.size != uncovered_files.size,
        "report_coverage_complete" => uncovered_files.empty?, "execution_authority_verified" => !allow_failures,
        "coverage_indices" => coverage_indices, "full_rspec_execution_complete" => expected_scope == "full" && !allow_failures,
        "missed_failure_evidence" => "unknown" }
    end
    private_class_method :execution_evidence

    def observed_id_sample(ids)
      ids.select { |id| id.bytesize <= MAX_OBSERVED_ID_BYTES }.first(MAX_OBSERVED_IDS)
    end
    private_class_method :observed_id_sample

    def execution_report_rows(bytes, receipt)
      execution_report(bytes, receipt, allow_failures: false).fetch("examples")
    end

    def execution_report(bytes, receipt, allow_failures:)
      check(bytes.is_a?(String) && bytes.bytesize.between?(1, LIMIT) &&
        Digest::SHA256.hexdigest(bytes) == receipt["report_sha256"], "execution_report_digest_mismatch")
      report = JSON.parse(bytes)
      check(report.is_a?(Hash) && report["examples"].is_a?(Array) && report["summary"].is_a?(Hash), "execution_report_invalid")
      rows = report.fetch("examples")
      summary = report.fetch("summary")
      statuses = allow_failures ? %w[passed pending failed] : %w[passed pending]
      check(rows.all? { |row| row.is_a?(Hash) && row["id"].is_a?(String) && row["id"].bytesize.between?(1, 4096) && statuses.include?(row["status"]) } &&
        summary["example_count"] == rows.size && summary["failure_count"] == rows.count { |row| row["status"] == "failed" } &&
        summary["errors_outside_of_examples_count"].is_a?(Integer) && summary["errors_outside_of_examples_count"] >= 0 &&
        (allow_failures || summary["errors_outside_of_examples_count"] == 0) &&
        summary["pending_count"] == rows.count { |row| row["status"] == "pending" }, "execution_report_invalid")
      report
    rescue JSON::ParserError
      raise Unavailable, "execution_report_invalid"
    end
  end
end
