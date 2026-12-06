# frozen_string_literal: true

module Inbox
  class MergeApproval
    APPROVAL_SIGNALS = %w[owner_approved reviews_fresh].freeze
    STALLED_EXECUTION_WINDOW = 30.days
    STALLED_EXECUTION_STATUSES = AgentRun::TERMINAL_FAILURE_STATUSES.freeze

    def self.call(issue, phase_authorized: nil, technical_blocked: nil)
      new(issue, phase_authorized:, technical_blocked:).call
    end

    # @spec OPERATOR-INBOX-002K
    def self.for_issues(issues, phase_authorizations: {})
      issues = issues.to_a
      blocked_ids = PullRequests::TechnicalMergeBlockers.blocked_issue_ids(issues).to_set
      issues.filter_map do |issue|
        call(issue, phase_authorized: phase_authorizations[issue.id], technical_blocked: blocked_ids.include?(issue.id))
      end
    end

    # Narrows to rows that could plausibly need an operator before falling back
    # to Ruby for the full `call` signal check (`APPROVAL_SIGNALS`), so
    # counting/listing stays a bounded scan instead of one Issue
    # instantiation per open, ready PR on the account. Shared by
    # `Inbox::Count` and `Inbox::Availability` so the candidate definition
    # can't drift between the badge, the filters dialog, and the queue.
    # @spec AUTO-MERGE-009 INBOX-FOUNDATION-008 INBOX-FOUNDATION-011 OPERATOR-INBOX-002K LABEL-CONTROL-004
    def self.candidates(project_ids)
      stalled_execution_condition = self.stalled_execution_condition

      Issue
        .joins(:project)
        .preload(:project)
        .select(Issue.arel_table[Arel.star], Arel.sql("(#{stalled_execution_condition}) AS stalled_execution_candidate"))
        .where(
          project_id: project_ids,
          is_pull_request: true,
          github_state: "open",
          merge_permission_rejected_at: nil
        )
        .where(candidate_conditions(stalled_execution_condition))
    end

    def self.candidate_conditions(stalled_execution_condition)
      Issue.sanitize_sql_array([
          "(projects.label_integration_mode <> 'ignored' AND issues.labels @> :hold_label::jsonb) OR " \
          "(projects.label_integration_mode = 'ignored' AND issues.hold_for_review = TRUE) OR (" \
          "issues.pr_review_phase = 'ready' AND issues.auto_merge_evaluated_at IS NOT NULL AND " \
          "issues.auto_merge_blockers IS NOT NULL AND (" \
          "projects.auto_merge_mode = 'off' OR projects.owner_reviewer_login IS NOT NULL)) OR " \
          "(issues.pr_review_phase = 'draft' AND #{stalled_execution_condition})",
        hold_label: [ Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL ].to_json
      ])
    end
    private_class_method :candidate_conditions

    def self.stalled_execution_condition
      Issue.sanitize_sql_array([
        "EXISTS (SELECT 1 FROM agent_runs WHERE agent_runs.project_id = issues.project_id " \
        "AND agent_runs.goal = 'create_pr' AND agent_runs.pull_request_number = issues.github_number " \
        "AND agent_runs.status IN (:stalled_statuses) " \
        "AND COALESCE(agent_runs.completed_at, agent_runs.updated_at) >= :cutoff)",
        stalled_statuses: STALLED_EXECUTION_STATUSES,
        cutoff: STALLED_EXECUTION_WINDOW.ago
      ])
    end
    private_class_method :stalled_execution_condition

    def initialize(issue, phase_authorized: nil, technical_blocked: nil)
      @issue = issue
      @phase_authorized = phase_authorized
      @technical_blocked = technical_blocked
    end

    def call
      return unless candidate?

      Snapshot.new(issue:, blockers: failed_blockers, phase_authorized:, stalled_execution: stalled_execution?)
    end

    class Snapshot
      attr_reader :blockers, :issue, :phase_authorized, :stalled_execution

      def initialize(issue:, blockers:, phase_authorized: nil, stalled_execution: false)
        @issue = issue
        @blockers = blockers
        @phase_authorized = phase_authorized
        @stalled_execution = stalled_execution
      end

      def summary
        return "Human review requested before merging" if held_for_review?
        return "Automation stopped before review readiness" if stalled_execution?
        return "Approval is stale for the current revision" if stale_approval?
        return "Human review required before manual merge" if manual_merge? && approval_required?
        return "Manual merge decision required" if manual_merge?

        "Waiting for owner approval"
      end

      def waiting_since
        issue.awaiting_approval_since || issue.github_updated_at
      end

      # A presentation contract derived from the assessment state, rather than
      # from its human-readable summary. The web, API, and chat surfaces share
      # it so a project with per-PR auto-merge activation cannot receive the
      # manual-merge instructions (or vice versa).
      # @spec OPERATOR-INBOX-002K
      def guidance
        {
          heading: guidance_heading,
          instruction: guidance_instruction,
          automatic_merge_active: automatic_merge_active?,
          stale_approval: stale_approval?,
          stalled_execution: stalled_execution?,
          approval_evidence: approval_evidence,
          blockers: display_blockers
        }
      end

      private

      def stale_approval?
        blockers.any? { |blocker| blocker["signal"] == "reviews_fresh" }
      end

      def held_for_review?
        issue.held_for_review?
      end

      def stalled_execution?
        stalled_execution
      end

      def manual_merge?
        !automatic_merge_active?
      end

      def approval_required?
        blockers.any? { |blocker| blocker["signal"] == "owner_approved" }
      end

      def automatic_merge_active?
        Automation::FeatureActivation.human_pull_request_auto_merge_enabled?(
          project: issue.project,
          pull_request: issue,
          phase_authorized: phase_authorized
        )
      end

      def guidance_heading
        return "Human review is on hold" if held_for_review?
        return "Automation stopped before review readiness" if stalled_execution?
        return "Approval is stale for the current revision" if stale_approval?
        return "Manual merge decision on GitHub" if manual_merge?

        "Review on GitHub"
      end

      def guidance_instruction
        return held_review_instruction if held_for_review?
        return stalled_execution_instruction if stalled_execution?
        return stale_approval_instruction if stale_approval?
        return "Review the current changes and make the manual merge decision on GitHub. Approval alone does not clear this Inbox item; Paid will not merge this pull request automatically." if manual_merge?

        "Approve the current revision on GitHub. Paid will reevaluate it on a later scan, subject to all remaining checks and policy."
      end

      def held_review_instruction
        return "Review the current changes and make the manual merge decision on GitHub. Approval alone does not clear this Inbox item; Paid will not merge this pull request automatically." if manual_merge?

        "Review the current changes and remove the hold when automatic merging may resume."
      end

      def stalled_execution_instruction
        "Review the current changes on GitHub. Paid has not confirmed this pull request is merge-ready and will reassess it after execution recovery completes."
      end

      def stale_approval_instruction
        explanation = "Commits were added after the recorded approval, so Paid treats that approval as stale even if GitHub still shows Approved."
        return "#{explanation} Review the current changes and make the manual merge decision on GitHub. Re-approval alone will not cause Paid to merge it." if manual_merge?

        "#{explanation} Review and approve the current revision on GitHub; Paid will reevaluate it on a later scan, subject to all remaining checks and policy."
      end

      def display_blockers
        blockers.map do |blocker|
          blocker.merge("next_action" => blocker_next_action(blocker))
        end
      end

      def blocker_next_action(blocker)
        return guidance_instruction if blocker["signal"].in?(APPROVAL_SIGNALS)

        blocker["next_action"]
      end

      # @spec OPERATOR-INBOX-002K
      def approval_evidence
        evidence = stale_approval_blocker&.fetch("approval_evidence", {})&.deep_stringify_keys || {}
        stale_entries = approval_evidence_stale_entries(evidence)
        return {} if stale_entries.empty? && issue.auto_merge_evaluated_at.blank?

        current_revision = stale_entries.first&.fetch("current_revision") ||
          evidence["current_revision"] ||
          issue.last_scanned_head_sha
        assessed_at = issue.auto_merge_evaluated_at&.iso8601

        enriched = stale_entries.map do |entry|
          approved_revision = entry["approved_revision"]
          entry.merge(
            "assessed_at" => assessed_at,
            "comparison_url" => comparison_url(approved_revision, current_revision)
          ).compact
        end
        return {} if enriched.empty?

        { "stale_approvals" => enriched, "current_revision" => current_revision }.compact
      end

      # Returns the per-approvals evidence in the canonical array shape,
      # converting snapshots written by the legacy single-approval schema
      # (the owner's evidence only — see #4519) into a single-entry array
      # so the view never has to branch on the snapshot shape.
      def approval_evidence_stale_entries(evidence)
        return Array(evidence["stale_approvals"]) if evidence["stale_approvals"].present?

        legacy = {
          "approved_revision" => evidence["approved_revision"],
          "approved_at" => evidence["approved_at"],
          "current_revision" => evidence["current_revision"]
        }.compact
        legacy.empty? ? [] : [ legacy ]
      end

      def stale_approval_blocker
        blockers.find { |blocker| blocker["signal"] == "reviews_fresh" }
      end

      def comparison_url(approved_revision, current_revision)
        return if approved_revision.blank? || current_revision.blank?

        "#{issue.project.github_url}/compare/#{approved_revision}...#{current_revision}"
      end
    end

    private

    attr_reader :issue, :phase_authorized

    def candidate?
      # @spec AUTO-MERGE-009 INBOX-FOUNDATION-008 INBOX-FOUNDATION-011 OPERATOR-INBOX-002K LABEL-CONTROL-004
      return false unless reviewable_pr?
      return true if held_for_review?
      return false if technically_blocked?
      return true if stalled_execution?
      return false unless normal_reviewable_pr?
      return false if manual_merge? && automatic_merge_active?

      manual_merge? ? manual_action_required? : approval_only_blockers?
    end

    def technically_blocked?
      return @technical_blocked unless @technical_blocked.nil?

      PullRequests::TechnicalMergeBlockers.blocked?(issue)
    end

    def reviewable_pr?
      issue.is_pull_request? &&
        issue.github_state == "open" &&
        !issue.merge_permission_rejected?
    end

    def normal_reviewable_pr?
      issue.pr_review_phase == "ready" && (manual_merge? || automatic_merge_configured?)
    end

    def held_for_review?
      issue.held_for_review?
    end

    def stalled_execution?
      return @stalled_execution if defined?(@stalled_execution)
      return @stalled_execution = false unless issue.pr_review_phase == "draft"

      if issue.has_attribute?(:stalled_execution_candidate)
        return @stalled_execution = issue.stalled_execution_candidate
      end

      @stalled_execution = AgentRun
        .where(project_id: issue.project_id, goal: "create_pr", pull_request_number: issue.github_number)
        .where(status: STALLED_EXECUTION_STATUSES)
        .where("COALESCE(completed_at, updated_at) >= ?", STALLED_EXECUTION_WINDOW.ago)
        .exists?
    end

    def approval_only_blockers?
      issue.project.owner_reviewer_login.present? &&
        blockers_snapshot.present? &&
        failed_blockers.any? &&
        not_evaluated_blockers.empty? &&
        failed_blockers.all? { |blocker| APPROVAL_SIGNALS.include?(blocker["signal"]) }
    end

    def manual_merge?
      issue.project.auto_merge_mode == "off"
    end

    def automatic_merge_active?
      Automation::FeatureActivation.human_pull_request_auto_merge_enabled?(
        project: issue.project,
        pull_request: issue,
        phase_authorized: phase_authorized
      )
    end

    # Candidacy is determined by the configured merge lane. Phase relevance
    # decides whether the resulting request is actionable or disabled.
    def automatic_merge_configured?
      Automation::FeatureActivation.human_pull_request_auto_merge_enabled?(
        project: issue.project,
        pull_request: issue,
        phase_authorized: true
      )
    end

    def manual_action_required?
      blockers_snapshot.present? &&
        not_evaluated_blockers.empty? &&
        failed_blockers.all? { |blocker| APPROVAL_SIGNALS.include?(blocker["signal"]) }
    end

    def blockers_snapshot
      return @blockers_snapshot if defined?(@blockers_snapshot)

      @blockers_snapshot =
        if issue.auto_merge_evaluated_at.present? && issue.auto_merge_blockers.is_a?(Hash)
          issue.auto_merge_blockers.deep_stringify_keys
        end
    end

    def failed_blockers
      blockers_snapshot&.fetch("failed", []) || []
    end

    def not_evaluated_blockers
      blockers_snapshot&.fetch("not_evaluated", []) || []
    end
  end
end
