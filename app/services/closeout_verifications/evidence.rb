# frozen_string_literal: true

require "digest"

module CloseoutVerifications
  # Bounded primary evidence for semantic acceptance. Currentness requires
  # reviewed bindings and lifetime; a passing command never satisfies a criterion.
  # @spec PARTIAL-CLOSEOUT-057
  class Evidence
    MAX_CURRENT_RECORDS = 12
    MAX_HISTORY_RECORDS = 8
    MAX_OMITTED_CRITERIA = 12
    MAX_ERROR = 2_000
    MAX_OUTPUT_BYTES = 2_000
    MAX_NATIVE_OUTPUT_BYTES = TechnicalPrerequisites::ValidateExecution::MAX_OUTPUT_BYTES
    MAX_COMMAND_BYTES = 1_000

    Row = Data.define(:id, :issue_id, :pr_number, :base_sha, :criterion_key,
      :recipe_version, :recipe_digest, :mapping_id, :completed_at, :verification_result,
      :target_revision, :environment_class, :measurement_attempt_id, :generation, :receipt_digest,
      :expected_head_sha, :provider_request)
    ATTRIBUTE_COLUMNS = %i[id issue_id source_pull_request_number base_commit_sha closeout_criterion_key
      closeout_recipe_version closeout_recipe_digest closeout_mapping_id completed_at verification_result
      closeout_target_revision closeout_environment closeout_measurement_attempt_id closeout_verification_generation
      closeout_receipt_digest expected_remote_head_sha].freeze
    PLUCK_COLUMNS = [ *ATTRIBUTE_COLUMNS,
      Arel.sql("external_metadata #> '{closeout_verification,hosted_ci}'") ].freeze

    def self.records_for(issue, runs: nil)
      records = runs ? bound(project_records([ issue ], rows: rows_for(runs))) : records_for_issues([ issue ])
      records.fetch(issue.id, [])
    end

    def self.records_for_issues(issues)
      bound(project_records(issues))
    end

    # Complete current terminal observations may authorize a report-only audit,
    # never ordinary implementation or a semantic acceptance verdict.
    # @spec STAGED-CLOSEOUT-ADOPTION-015
    def self.audit_ready?(issue) = audit_ready_records?(records_for(issue))

    def self.audit_ready_records?(records)
      complete = records.none? { |record| incomplete?(record) }
      outcomes = %w[passed observed failed unavailable timeout setup_failed cleanup_failed partial missing]
      complete && records.any? { |record| record["current"] && record["outcome"].in?(outcomes) }
    end

    def self.incomplete?(record)
      record["evidence_truncated"] || record["omitted_record_count"].to_i.positive? ||
        record["omitted_current_record_count"].to_i.positive?
    end
    private_class_method :incomplete?

    def self.current_for_run?(agent_run)
      return false unless agent_run.issue

      project_records([ agent_run.issue ]).fetch(agent_run.issue_id, []).any? do |record|
        record["verification_run_id"] == agent_run.id && record["current"]
      end
    end

    # Only elapsed TTL permits automatic renewal of a successful observation.
    # Missing, changed or truncated evidence requires responsible repair first.
    # @spec STAGED-CLOSEOUT-ADOPTION-020
    def self.renewal_blocker_for(agent_run)
      return "renewal_evidence_unavailable" unless agent_run.issue

      record = project_records([ agent_run.issue ]).fetch(agent_run.issue_id, [])
        .find { |candidate| candidate["verification_run_id"] == agent_run.id }
      renewal_blocker_for_record(record)
    end

    def self.renewal_blocker_for_record(record)
      return "renewal_evidence_unavailable" unless record.present?
      return "result_current" if record["current"]
      return "renewal_evidence_invalid" if incomplete?(record) || record["evidence_truncated"] || !record["receipt_integrity_recorded"]
      return if record["stale_reasons"] == [ "verification_expired" ]

      "renewal_evidence_invalid"
    end

    # Hash order can change during JSONB persistence without changing a receipt.
    # @spec STAGED-CLOSEOUT-ADOPTION-020
    def self.receipt_digest_for(evidence)
      Digest::SHA256.hexdigest(JSON.generate(canonical_receipt(evidence)))
    end

    class << self
      alias_method :receipt_digest, :receipt_digest_for
    end

    def self.canonical_receipt(value)
      return value.map { |entry| canonical_receipt(entry) } if value.is_a?(Array)
      return value.to_h { |key, entry| [ key.to_s, canonical_receipt(entry) ] }.sort.to_h if value.is_a?(Hash)

      value
    end
    private_class_method :canonical_receipt

    def self.project_records(issues, rows: nil)
      records = issues.index_by(&:id).transform_values { [] }
      return records if records.empty?

      rows ||= fetch_rows(issues)
      return records if rows.empty?

      issues_by_id = issues.index_by(&:id)
      mappings = StagedCloseoutMapping.where(id: rows.filter_map(&:mapping_id)).includes(:project, :policy_amendments).index_by(&:id)
      preparations = ImmutableInputs.builds_for(rows, issues:)
      auxiliary_project_ids = preparations.empty? ? [] : ImmutableInputs.projects_with_auxiliary_inputs(issues.map(&:project_id).uniq)
      merged_shas = merged_shas_for(issues_by_id, rows)
      measurements = TrustedMeasurementAttempt.where(id: rows.filter_map(&:measurement_attempt_id),
        issue_id: records.keys, project_id: issues.map(&:project_id)).index_by(&:id)
      live_revision = TrustedMeasurements::DeploymentSignal.current if rows.any? { |row| row.target_revision.present? }
      observed_at = Time.current
      latest_ids = rows.reject { |row| mappings[row.mapping_id]&.execution_path == "hosted_ci" }
        .to_h { |row| [ [ row.issue_id, row.criterion_key ], row.id ] }
      rows.each do |row|
        records[row.issue_id] << present(row, mapping: mappings[row.mapping_id],
          merged_sha: merged_shas[[ row.issue_id, row.pr_number ]], issue: issues_by_id.fetch(row.issue_id),
          superseded: mappings[row.mapping_id]&.execution_path != "hosted_ci" && latest_ids[[ row.issue_id, row.criterion_key ]] != row.id, observed_at:,
          measurement: measurements[row.measurement_attempt_id], live_revision:, preparations:, auxiliary_project_ids:)
      end
      records.transform_values { |entries| deduplicate_hosted_records(entries) }
    end
    private_class_method :project_records

    def self.rows_for(runs)
      runs.select { |run| run.status.in?(CloseoutVerifications::Execute::TERMINAL_STATUSES) }
        .sort_by(&:id).map do |run|
          attributes = ATTRIBUTE_COLUMNS.map { |column| run.public_send(column) }
          Row.new(*attributes, run.external_metadata.dig("closeout_verification", "hosted_ci"))
        end
    end
    private_class_method :rows_for

    def self.revision_for(issue, records: nil)
      records ||= records_for(issue)
      return if records.empty?

      Digest::SHA256.hexdigest(JSON.generate(revision_records(records)))
    end

    HOSTED_WRAPPER_FIELDS = %w[verification_run_id generation recorded_at completed_at expires_at
      hosted_observed_at receipt_digest].freeze

    # @spec HOSTED-CI-EVIDENCE-009
    def self.revision_records(records)
      return records.map { |record| record.except("recorded_at") } unless records.any? { |record| record["kind"] == "hosted_ci" }

      native, hosted = records.partition { |record| record["kind"] != "hosted_ci" }
      native.map { |record| record.except("recorded_at") } + hosted.map { |record| canonical(record.except(*HOSTED_WRAPPER_FIELDS)) }
        .uniq.sort_by { |record| JSON.generate(record) }
    end
    private_class_method :revision_records

    def self.deduplicate_hosted_records(records)
      native, hosted = records.partition { |record| record["kind"] != "hosted_ci" }
      unique = hosted.group_by { |record| canonical(record.except(*HOSTED_WRAPPER_FIELDS, "current", "stale_reasons")) }
        .values.map { |group| group.max_by { |record| [ record["current"] ? 1 : 0, record["verification_run_id"] ] } }
      (native + unique).sort_by { |record| record["verification_run_id"] }
    end
    private_class_method :deduplicate_hosted_records

    def self.canonical(value)
      case value
      when Hash then value.keys.sort.to_h { |key| [ key, canonical(value[key]) ] }
      when Array then value.map { |entry| canonical(entry) }
      else
        value.respond_to?(:to_h) ? canonical(value.to_h) : value
      end
    end
    private_class_method :canonical

    def self.fetch_rows(issues)
      scopes = issues.group_by(&:project_id).map do |project_id, group|
        AgentRun.where(project_id:, issue_id: group.map(&:id))
      end
      scope = scopes.reduce { |combined, candidate| combined.or(candidate) }
        .where(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, synthetic: true,
          status: CloseoutVerifications::Execute::TERMINAL_STATUSES)
      scope.order(:id).pluck(*PLUCK_COLUMNS).map { |columns| Row.new(*columns) }
    end
    private_class_method :fetch_rows

    def self.merged_shas_for(issues_by_id, rows)
      numbers_by_project = rows.group_by { |row| issues_by_id.fetch(row.issue_id).project_id }
        .transform_values { |group| group.map(&:pr_number).uniq }
      sha_by_project_and_number = numbers_by_project.flat_map do |project_id, numbers|
        Issue.where(project_id:, is_pull_request: true, pr_review_phase: "merged", github_number: numbers)
          .pluck(:github_number, :merged_commit_sha).map { |number, sha| [ [ project_id, number ], sha ] }
      end.to_h
      rows.to_h do |row|
        key = [ issues_by_id.fetch(row.issue_id).project_id, row.pr_number ]
        [ [ row.issue_id, row.pr_number ], sha_by_project_and_number[key] ]
      end
    end
    private_class_method :merged_shas_for

    def self.present(row, mapping:, merged_sha:, issue:, superseded:, observed_at:, measurement:, live_revision:, preparations:, auxiliary_project_ids:)
      evidence = row.verification_result.to_h[CloseoutVerifications::Execute::EVIDENCE_KEY].to_h
      technical = evidence["technical_evidence"].to_h
      native = technical["native"].to_h
      proof = evidence["immutable_inputs"]
      preparation = preparations[proof["build_id"]] if proof.is_a?(Hash)
      reasons = stale_reasons(row, mapping:, merged_sha:, issue:, evidence:, measurement:, live_revision:, preparation:, auxiliary_project_ids:)
      reasons << "superseded_result" if superseded
      expires_at = row.completed_at + mapping.freshness_seconds if row.completed_at && mapping && !RetryPolicy.version_bound?(mapping)
      if reasons.empty?
        if row.completed_at.nil?
          reasons << "verification_time_unavailable"
        elsif row.completed_at > observed_at
          reasons << "verification_time_in_future"
        elsif expires_at && expires_at <= observed_at
          reasons << "verification_expired"
        end
      end
      strings = { "error" => [ evidence["error"].to_s, MAX_ERROR ],
        "command" => [ evidence["command"].to_s, MAX_COMMAND_BYTES ],
        "stdout" => [ native["stdout"].to_s, MAX_NATIVE_OUTPUT_BYTES ],
        "stderr" => [ native["stderr"].to_s, MAX_NATIVE_OUTPUT_BYTES ] }
      record = {
        "verification_run_id" => row.id, "mapping_id" => row.mapping_id, "generation" => row.generation,
        "source_issue_id" => issue.id, "project_id" => issue.project_id,
        "criterion_key" => row.criterion_key, "pr_number" => row.pr_number, "target_sha" => row.target_revision.presence || row.base_sha,
        "recipe_version" => row.recipe_version, "recipe_digest" => row.recipe_digest,
        "outcome" => evidence["outcome"], "recorded_at" => evidence["recorded_at"],
        "completed_at" => row.completed_at&.utc&.iso8601(6), "expires_at" => expires_at&.utc&.iso8601(6),
        "freshness_seconds" => mapping&.freshness_seconds,
        "error" => bounded(*strings.fetch("error")), "error_truncated" => strings.fetch("error").first.bytesize > MAX_ERROR,
        "command" => bounded(*strings.fetch("command")),
        "native" => { "exit_code" => native["exit_code"], "stdout" => bounded(*strings.fetch("stdout")),
          "stderr" => bounded(*strings.fetch("stderr")) },
        "environment" => evidence["environment"].to_h.slice("container_id", "container_host", "mapping_environment_class")
          .transform_values { |value| value.nil? ? nil : bounded(value.to_s, 250) },
        "cleanup_completed" => technical.dig("cleanup", "completed"),
        "evidence_truncated" => native_output_truncated?(native) || strings.values.any? { |value, limit| value.bytesize > limit },
        "receipt_digest" => row.receipt_digest.presence || Digest::SHA256.hexdigest(JSON.generate(evidence.except("recorded_at"))),
        "receipt_integrity_recorded" => receipt_integrity_recorded?(row, mapping:, evidence:),
        "current" => reasons.empty?,
        "stale_reasons" => reasons
      }
      record.merge!(measurement_fields(row, evidence, record)) if live_target?(row, mapping)
      if mapping&.execution_path == "hosted_ci" || evidence["hosted_ci"].is_a?(Hash)
        hosted = HostedCiEvidence.call(row:, mapping:, issue:, evidence:, observed_at:)
        record.except!("native", "command", "cleanup_completed")
        record.merge!(hosted.fields)
        record["stale_reasons"] = (reasons + hosted.reasons).uniq
        record["current"] = record["stale_reasons"].empty?
      end
      record
    end
    private_class_method :present

    def self.native_output_truncated?(native)
      return native["output_truncated"] != false if native.key?("output_truncated")

      %w[stdout stderr].any? { |stream| native[stream].to_s.bytesize >= MAX_NATIVE_OUTPUT_BYTES }
    end
    private_class_method :native_output_truncated?

    def self.bounded(value, limit)
      value.byteslice(0, limit).to_s.scrub("")
    end
    private_class_method :bounded

    def self.stale_reasons(row, mapping:, merged_sha:, issue:, evidence:, measurement:, live_revision:, preparation:, auxiliary_project_ids:)
      return [ "mapping_revoked" ] unless mapping&.current?
      return [ "mapping_scope_mismatch" ] unless mapping.issue_id == issue.id &&
        mapping.project_id == issue.project_id && mapping.account_id == mapping.project.account_id && mapping.criterion_key == row.criterion_key

      reasons = []
      reasons << "recipe_changed" if mapping.target_version != row.recipe_version || mapping.target_digest != row.recipe_digest ||
        (mapping.execution_path != "hosted_ci" && !StagedCloseoutAdoption::Mappings.target_current?(mapping:, project: mapping.project))
      if live_target?(row, mapping)
        reasons.concat(live_stale_reasons(row, mapping:, issue:, evidence:, measurement:, live_revision:))
      else
        reasons << "target_changed" if merged_sha.blank? || merged_sha != row.base_sha
      end
      reasons << "intent_changed" if mapping.criterion_digest != StagedCloseoutMapping.digest_for(issue:, criterion_key: mapping.criterion_key)
      reasons << "environment_changed" if environment_changed?(evidence, mapping)
      # Prepared-input provenance is a version-bound claim. A time-bound
      # renewal may retain it, but must not become stale merely because that
      # optional proof is unavailable or changes.
      if RetryPolicy.version_bound?(mapping)
        unless ImmutableInputs.current?(row:, mapping:, evidence:, build: preparation, auxiliary_project_ids:)
          reasons << "immutable_inputs_unavailable_or_changed"
        end
      end
      reasons.concat(receipt_integrity_reasons(row, mapping:, evidence:))
      expected = { "source_issue_id" => issue.id, "criterion" => row.criterion_key, "source_pr_number" => row.pr_number,
        "merged_commit_sha" => row.base_sha, "recipe_version" => row.recipe_version,
        "recipe_digest" => row.recipe_digest, "mapping_id" => row.mapping_id }
      expected["generation"] = row.generation unless row.generation.zero? && !evidence.key?("generation")
      reasons << "verification_identity_mismatch" unless expected.all? { |key, value| evidence[key].to_s == value.to_s }
      reasons
    end
    private_class_method :stale_reasons

    # Under a reviewed renewal policy, a changed recorded technical receipt is stale.
    # Only version-bound currentness requires the integrity record itself;
    # time-bound evidence without one, such as a setup failure that produced no
    # native result, stays usable and is only ineligible for renewal.
    # @spec STAGED-CLOSEOUT-ADOPTION-020 STAGED-CLOSEOUT-ADOPTION-021
    def self.receipt_integrity_reasons(row, mapping:, evidence:)
      version_bound = RetryPolicy.version_bound?(mapping)
      return [] unless version_bound ||
        (RetryPolicy.reviewed_receipt_bindings?(mapping) && mapping.execution_path == "technical_prerequisite")

      digest = receipt_digest_for(evidence)
      recorded = row.verification_result["closeout_verification_digest"]
      reasons = []
      reasons << "receipt_integrity_changed" if row.receipt_digest.present? && row.receipt_digest != digest
      reasons << "receipt_integrity_unavailable_or_changed" if recorded != digest && (version_bound || recorded.present?)
      reasons << "native_evidence_unavailable" if version_bound && !native_result?(evidence)
      reasons
    end
    private_class_method :receipt_integrity_reasons

    # @spec STAGED-CLOSEOUT-ADOPTION-020
    def self.receipt_integrity_recorded?(row, mapping:, evidence:)
      return true unless mapping&.execution_path == "technical_prerequisite"

      row.verification_result["closeout_verification_digest"] == receipt_digest_for(evidence) && native_result?(evidence)
    end
    private_class_method :receipt_integrity_recorded?

    def self.native_result?(evidence)
      native = evidence.dig("technical_evidence", "native")
      native.is_a?(Hash) && native["exit_code"].is_a?(Integer)
    end
    private_class_method :native_result?

    def self.live_target?(row, mapping)
      row.target_revision.present? || mapping&.stage == "live_environment"
    end
    private_class_method :live_target?

    def self.live_stale_reasons(row, mapping:, issue:, evidence:, measurement:, live_revision:)
      reasons = []
      reasons << "target_changed" if live_revision.blank? || row.target_revision != live_revision
      reasons << "environment_changed" unless row.environment_class == mapping.environment_class && row.environment_class == Rails.env.to_s
      reasons << "verification_identity_mismatch" unless evidence["target_revision"] == row.target_revision &&
        evidence["measurement_attempt_id"] == row.measurement_attempt_id
      unless measurement && measurement.account_id == mapping.account_id && measurement.project_id == issue.project_id &&
          measurement.issue_id == issue.id && measurement.external_issue_number == issue.github_number &&
          measurement.criterion_key == row.criterion_key && measurement.check_key == mapping.target_key &&
          measurement.check_version.to_s == row.recipe_version && measurement.deployed_revision == row.target_revision
        return reasons + [ "measurement_unavailable_or_mismatched" ]
      end

      unless measurement.status == evidence["measurement_status"] && measurement.result == evidence["measurement_result"] &&
          measurement.failure_reason.to_s == evidence["measurement_failure_reason"].to_s &&
          measurement.executed_at&.utc&.iso8601(6) == evidence["measurement_executed_at"]
        reasons << "measurement_changed"
      end
      reasons
    end
    private_class_method :live_stale_reasons

    def self.measurement_fields(row, evidence, record)
      raw_result = evidence["measurement_result"]
      result = raw_result.is_a?(Hash) ? raw_result : {}
      encoded = JSON.generate(result)
      truncated = encoded.bytesize > MAX_OUTPUT_BYTES || row.target_revision.to_s.bytesize > 250 ||
        evidence["measurement_failure_reason"].to_s.bytesize > MAX_ERROR
      {
        "stage" => "live_environment", "target_revision" => bounded(row.target_revision.to_s, 250),
        "measurement_attempt_id" => row.measurement_attempt_id,
        "measurement_status" => bounded(evidence["measurement_status"].to_s, 50),
        "measurement_executed_at" => bounded(evidence["measurement_executed_at"].to_s, 50),
        "measurement_failure_reason" => bounded(evidence["measurement_failure_reason"].to_s, MAX_ERROR),
        "measurement_result" => truncated ? bounded(encoded, MAX_OUTPUT_BYTES) : result,
        "evidence_truncated" => record["evidence_truncated"] || truncated
      }
    end
    private_class_method :measurement_fields

    def self.environment_changed?(evidence, mapping)
      mapping.environment_class.present? && evidence.dig("environment", "mapping_environment_class") != mapping.environment_class
    end
    private_class_method :environment_changed?

    def self.bound(records)
      records.transform_values do |entries|
        current, history = entries.partition { |record| record["current"] }
        omitted_current = current.first([ current.size - MAX_CURRENT_RECORDS, 0 ].max)
        omitted_history = history.first([ history.size - MAX_HISTORY_RECORDS, 0 ].max)
        selected = history.last(MAX_HISTORY_RECORDS) + current.last(MAX_CURRENT_RECORDS)
        next selected if selected.empty?

        selected[0] = selected.first.merge(omission_fields(omitted_history, omitted_current))
        selected
      end
    end
    private_class_method :bound

    def self.omission_fields(history, current)
      fields = {}
      if history.any?
        fields["omitted_record_count"] = history.size
        fields["omitted_revision"] = omission_revision(history)
      end
      if current.any?
        fields["omitted_current_record_count"] = current.size
        fields["omitted_current_criteria"] = current.first(MAX_OMITTED_CRITERIA).map do |record|
          bounded(record["criterion_key"].to_s, 250)
        end
        fields["omitted_current_revision"] = omission_revision(current)
      end
      fields
    end
    private_class_method :omission_fields

    def self.omission_revision(records)
      Digest::SHA256.hexdigest(JSON.generate(revision_records(records)))
    end
    private_class_method :omission_revision
  end
end
