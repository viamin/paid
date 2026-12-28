# frozen_string_literal: true

module PullRequests
  # @spec AUTO-MERGE-021
  class RepeatedRepairFailure
    HEAD_KEY = "admitted_pr_head"
    FAILURE_KEY = "pr_repair_failure"
    # Legacy terminal rows carry these machine-generated diagnostic prefixes.
    FAILURE_CODES = {
      "lockfile_inspection" => /\APost-run dependency lockfile validation failed: Unable to inspect dependency lockfiles/,
      "workspace_disk_full" => /\AClone failed:.*No space left on device/m,
      "egress_gateway_missing" => /\AEgress gateway setup failed: egress gateway container .*not found/
    }.freeze

    def self.call(issue:, head_sha:, focus:)
      return if head_sha.blank?

      runs = issue.project.agent_runs.where(source_pull_request_number: issue.github_number, goal: "create_pr",
        focus:, synthetic: false, execution_origin: "paid_native")
        .where.not(completed_at: nil)
        .where("trigger_type = 'automatic' OR external_metadata ->> 'automatic_authorization' = 'true' OR status = 'completed'")
      runs = runs.where("completed_at > ?", issue.operational_failure_reset_at) if issue.operational_failure_reset_at
      attempts = runs.order(completed_at: :desc, id: :desc).limit(2).to_a
      return unless attempts.size == 2 && attempts.all? { |run| failed_on?(run, head_sha) }

      reason = failure_code(attempts.first)
      return unless reason && failure_code(attempts.last) == reason

      { reason:, focus:, run_ids: attempts.map(&:id),
        release_condition: "Restore the failing capability and verify with a manual follow-up, or observe a new PR head." }
    end

    def self.failed_on?(run, head_sha)
      (run.automatic? || run.external_metadata["automatic_authorization"] == true) &&
        run.status == "failed" && run.result_commit_sha.blank? &&
        (run.expected_remote_head_sha.presence || run.external_metadata[HEAD_KEY]) == head_sha
    end

    def self.failure_code(run)
      recorded = run.external_metadata[FAILURE_KEY]
      return recorded if FAILURE_CODES.key?(recorded)

      FAILURE_CODES.find { |_code, pattern| pattern.match?(run.error_message.to_s) }&.first
    end

    private_class_method :failed_on?
  end
end
