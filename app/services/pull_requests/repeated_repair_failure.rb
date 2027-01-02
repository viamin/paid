# frozen_string_literal: true

module PullRequests
  # @spec AUTO-MERGE-021 AUTO-MERGE-025 AUTO-MERGE-026
  class RepeatedRepairFailure
    HEAD_KEY = "admitted_pr_head"
    FAILURE_KEY = "pr_repair_failure"
    ENVIRONMENT_UNAVAILABLE_KEY = "ci_environment_unavailable"
    # Legacy terminal rows carry these machine-generated diagnostic prefixes.
    FAILURE_CODES = {
      "lockfile_inspection" => /\APost-run dependency lockfile validation failed: Unable to inspect dependency lockfiles/,
      "workspace_disk_full" => /\AClone failed:.*No space left on device/m,
      "egress_gateway_missing" => /\AEgress gateway setup failed: egress gateway container .*not found/
    }.freeze

    def self.call(issue:, head_sha:, focus:, ci_evidence: nil)
      return if head_sha.blank?

      ci_evidence = ci_evidence.map(&:stringify_keys) if ci_evidence.is_a?(Array)
      issue.with_lock { evaluate(issue:, head_sha:, focus:, ci_evidence:) }
    end

    def self.evaluate(issue:, head_sha:, focus:, ci_evidence:)
      if focus == "ci_fix" && (blocker = environment_blocker(issue, head_sha))
        return { reason: ENVIRONMENT_UNAVAILABLE_KEY, focus:, head_sha:,
          release_condition: blocker.fetch("release_condition"), technical_blocker: blocker }
      end

      runs = AgentRun.pr_history_scope(project: issue.project, issue:, pr_number: issue.github_number)
        .where(goal: "create_pr",
        focus:, synthetic: false, execution_origin: "paid_native")
        .where.not(completed_at: nil)
        .where("trigger_type = 'automatic' OR external_metadata ->> 'automatic_authorization' = 'true' OR status = 'completed'")
      if issue.operational_failure_reset_at
        boundary = focus == "ci_fix" ? "created_at" : "completed_at"
        runs = runs.where("#{boundary} > ?", issue.operational_failure_reset_at)
      end
      attempts = runs.order(completed_at: :desc, id: :desc).limit(2).to_a
      if focus == "ci_fix"
        park = ci_no_change_park(ci_attempts(runs, ci_evidence), head_sha, ci_evidence)
        sync_ci_blocker(issue, head_sha, park)
        return park if park
      end
      return unless attempts.size == 2 && attempts.all? { |run| failed_on?(run, head_sha) }

      reason = failure_code(attempts.first)
      return unless reason && failure_code(attempts.last) == reason

      { reason:, focus:, run_ids: attempts.map(&:id),
        release_condition: "Restore the failing capability and verify with a manual follow-up, or observe a new PR head." }
    end

    # @spec AUTO-MERGE-025
    def self.ci_attempts(runs, evidence)
      ordered = runs.order(completed_at: :desc, id: :desc)
      return ordered.limit(2).to_a if evidence.blank?

      ordered.lazy.select do |run|
        run.status == "completed" || Ci::RepairEvidence.matches?(run.external_metadata[Ci::RepairEvidence::KEY], evidence)
      end.first(2)
    end

    def self.ci_no_change_park(attempts, head_sha, evidence)
      return unless attempts.size == 2

      recorded = attempts.first.external_metadata[Ci::RepairEvidence::KEY]
      return if recorded.blank? || (evidence.present? && !Ci::RepairEvidence.matches?(recorded, evidence))
      return unless attempts.all? do |run|
        automatic?(run) && run.status == "no_output" && run.error_message == "no_changes" &&
          run_head(run) == head_sha && (run.result_commit_sha.blank? || run.result_commit_sha == head_sha) &&
          run.external_metadata[Ci::RepairEvidence::KEY] == recorded
      end

      { reason: "ci_no_changes", focus: "ci_fix", head_sha:, failed_checks: recorded, run_ids: attempts.map(&:id),
        release_condition: "Inspect the failed checks and repair context; push a fix, verify a manual CI repair, " \
          "or explicitly reset operational failures to retry. New failure content permits re-evaluation; CI must still pass." }
    end

    def self.sync_ci_blocker(issue, head_sha, park)
      existing = TechnicalMergeBlockers.entries(issue).find { |entry| entry["key"] == "ci_no_changes" }
      if park
        reason = "CI repair made no Git changes after 2 attempts (runs #{park[:run_ids].join(', ')}). " \
          "Head #{head_sha}; failed checks: #{park[:failed_checks].pluck('name').join(', ')}."
        return if existing && existing["head_sha"] == head_sha && existing["reason"] == reason.truncate(500)
        unless issue.parent_issue && !issue.parent_issue.is_pull_request?
          park[:release_condition] = "Link a source issue to record the technical stop. #{park[:release_condition]}"
          return
        end

        TechnicalMergeBlockers.record!(issue:, actor: issue.project.effective_owner, key: "ci_no_changes", head_sha:,
          reason: reason.truncate(500), owner_issue_id: issue.parent_issue_id, release_condition: park[:release_condition])
      elsif existing
        TechnicalMergeBlockers.resolve_observed!(issue:, actor: issue.project.effective_owner, key: "ci_no_changes",
          version: existing["version"], head_sha:, evidence: "CI repair history, current head or failed-check evidence changed; re-evaluate repair. CI remains independently required.")
      end
    end

    def self.environment_blocker(issue, head_sha)
      TechnicalMergeBlockers.entries(issue).find do |entry|
        entry["key"] == ENVIRONMENT_UNAVAILABLE_KEY && entry["head_sha"] == head_sha
      end
    end

    def self.automatic?(run)
      run.automatic? || run.external_metadata["automatic_authorization"] == true
    end

    def self.run_head(run)
      run.expected_remote_head_sha.presence || run.external_metadata[HEAD_KEY]
    end

    def self.failed_on?(run, head_sha)
      automatic?(run) &&
        run.status == "failed" && run.result_commit_sha.blank? &&
        run_head(run) == head_sha
    end

    def self.failure_code(run)
      recorded = run.external_metadata[FAILURE_KEY]
      return recorded if FAILURE_CODES.key?(recorded)

      FAILURE_CODES.find { |_code, pattern| pattern.match?(run.error_message.to_s) }&.first
    end

    private_class_method :evaluate, :ci_attempts, :ci_no_change_park, :sync_ci_blocker, :environment_blocker,
      :automatic?, :run_head, :failed_on?
  end
end
