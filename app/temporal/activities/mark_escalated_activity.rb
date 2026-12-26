# frozen_string_literal: true

module Activities
  # Transitions a PR issue to the "escalated" phase. Used when the draft
  # review limit is reached and the owner needs to intervene.
  class MarkEscalatedActivity < BaseActivity
    activity_name "MarkEscalated"

    PAID_ESCALATED_LABEL = Issue::ESCALATED_LABEL
    COMMENT_MARKER = "<!-- paid:escalation-note -->"

    def execute(input)
      issue = Issue.find_by(id: input[:issue_id])
      return { updated: false } unless issue

      project = issue.project
      client = project.client
      phase_before = issue.pr_review_phase
      reason_key = resolve_escalation_reason(input)

      unless escalation_still_applies?(project, issue, reason_key:, current_head_sha: input[:current_head_sha])
        record_noop_decision(project, issue, reason: input[:reason], phase_before:)
        return { updated: false }
      end

      return { updated: false } unless ensure_standard_labels(project, issue)

      labels_before = issue.labels
      # The escalation is applied before the remote label writes: a decision
      # that no longer holds must not reach the pull request at all, not even
      # as a label.
      applied = apply_escalation(issue, reason_key:, phase_before:)
      unless applied[:applied]
        record_noop_decision(project, issue, reason: input[:reason], phase_before:)
        return { updated: false }
      end

      # The budget the escalation was applied against, not the one the
      # decision was made against: the reason shown to the owner must describe
      # the pull request's current spend.
      reason = applied[:budget]&.dig(:reason) || input[:reason]
      # Escalation invalidates the prior "ready" claim. Strip the label
      # before applying paid-escalated so human triage queues and any
      # "merge when green" automation never see a window where both
      # labels coexist on the same PR.
      remove_ready_label(client, project, issue, labels_before)
      add_phase_label(client, project, issue.github_number, PAID_ESCALATED_LABEL)
      post_escalation_comment(client, project, issue, reason, reason_key:, phase_before:)
      logger.info(
        message: "pr_review.marked_escalated",
        issue_id: issue.id,
        pr_number: issue.github_number
      )

      OrchestrationDecision.record(
        project: project,
        issue: issue,
        decision_point: "mark_escalated",
        action: "escalate",
        status: "applied",
        signals: {
          trigger: "escalate_to_owner",
          reason: reason,
          phase_before: phase_before
        },
        result: {
          updated: true,
          phase: issue.pr_review_phase
        }
      )

      { updated: true }
    end

    private

    # Applies the escalated phase under the pull request's row lock, and only
    # when the state the decision was made against still holds: the pull
    # request must still be in the phase the decision was made for, and a
    # token-limit escalation must still reach the current effective limit.
    # A delayed decision therefore cannot restore a hold the owner just
    # cleared, and an owner action that lands between validation and
    # application cannot be overwritten. The lock covers database work only;
    # the remote label writes and the comment happen after it is released.
    # @spec PR-ESCALATION-034
    def apply_escalation(issue, reason_key:, phase_before:)
      issue.with_lock do
        return { applied: false } unless issue.pr_review_phase == phase_before

        budget = token_limit_budget(issue, reason_key)
        return { applied: false } if budget && !token_limit_holds?(issue, budget)

        # The escalated phase is the whole hold — no pause flag. A system-set
        # scan exclusion would hide the PR from the scan that detects its
        # recovery. Queued runs are left alone: the hold governs what work is
        # decided next, not what is already in flight.
        #
        # `pr_escalation_started_at` bounds the paid-escalated label-event replay
        # to this escalation cycle: without it, an `unlabeled` event from a
        # previous cycle that the owner already dismissed can read as a fresh
        # owner removal on a subsequent re-escalation whose own label write
        # failed. Stamped even on same-phase re-escalations so the marker always
        # names the current cycle.
        # @spec PR-ESCALATION-002 @spec PR-ESCALATION-004 @spec PR-ESCALATION-019
        # @spec PR-ESCALATION-033
        # @spec PR-ESCALATION-025
        issue.update!(
          pr_review_phase: "escalated",
          pr_escalation_reason: reason_key,
          pr_escalation_started_at: Time.current,
          pr_escalation_head_sha: issue.last_scanned_head_sha,
          awaiting_approval_since: nil,
          labels: escalated_labels(issue)
        )
        { applied: true, budget: budget }
      end
    end

    # The pull request's current token budget, or nil for every escalation
    # reason other than the token cap.
    # @spec PR-ESCALATION-034
    def token_limit_budget(issue, reason_key)
      return unless reason_key == Issue::PR_ESCALATION_REASON_PR_AUTO_CONTINUE_TOKEN_LIMIT

      PullRequests::TokenBudget.call(project: issue.project, pr_number: issue.github_number, issue: issue)
    end

    # A token-cap escalation holds only while the recorded usage still
    # reaches the effective limit — which includes any allowance the owner
    # granted — and while the project's limits are not suspended.
    # @spec PR-ESCALATION-028 @spec PR-ESCALATION-034
    def token_limit_holds?(issue, budget)
      return false if issue.project.pr_escalation_limits_suspended?

      PullRequests::TokenBudget.breached?(budget)
    end

    # @spec PR-ESCALATION-028
    def escalation_still_applies?(project, issue, reason_key:, current_head_sha:)
      case reason_key
      when Issue::PR_ESCALATION_REASON_PR_AUTO_CONTINUE_TOKEN_LIMIT
        # Only the suspension is settled here; the token budget is measured
        # against current usage when the escalation is applied.
        !project.pr_escalation_limits_suspended?
      when Issue::PR_ESCALATION_REASON_FAILURE_STREAK
        failure_streak_still_holds?(
          project,
          issue,
          current_head_sha: current_head_sha
        )
      when Issue::PR_ESCALATION_REASON_OPERATIONAL_FAILURES
        progress_state = PullRequests::ProgressState.call(project:, issue:)
        operational_failure_breaker_holds?(issue, progress_state)
      when Issue::PR_ESCALATION_REASON_AWAITING_APPROVAL
        approval_wait_still_holds?(issue)
      else
        true
      end
    end

    # The approval-wait escalation was decided from a ready-phase scan. If the
    # PR left the ready phase, was closed, picked up a non-approval blocker
    # (failing CI, new review feedback, unresolved dependency, the
    # skip-auto-merge label), or became owner-approved before this activity
    # ran, the wait is over and escalating now would be stale — it would
    # tell the owner to approve a PR that is actually blocked for another
    # reason. Re-runs the scan's blocked_only_on_approval? check against
    # fresh GitHub data and the current approval-wait ceiling. A race-window
    # escalation that does sneak through is NOT self-clearing: escalated-phase
    # scanning is recovery-only, so it stays until the owner removes the label
    # or restarts the draft — which is why the re-validation above must stay
    # as complete as the scan's gate.
    # @spec PR-ESCALATION-024 @spec PR-ESCALATION-027
    def approval_wait_still_holds?(issue)
      project = issue.project
      client = project.client
      return false unless client
      return false unless approval_wait_exceeds_ceiling?(project, issue)

      PullRequests::BlockedOnlyOnApproval.call(
        project: project,
        client: client,
        issue: issue,
        logger: logger
      )
    end

    def approval_wait_exceeds_ceiling?(project, issue)
      ceiling_hours = project.pr_approval_escalation_hours.to_i
      return false if ceiling_hours <= 0
      return false if issue.awaiting_approval_since.blank?

      issue.awaiting_approval_since <= ceiling_hours.hours.ago
    end

    def operational_failure_breaker_holds?(issue, progress_state)
      progress_state.consecutive_operational_failures >= Activities::ScanPaidPrsActivity::MAX_CONSECUTIVE_OPERATIONAL_FAILURES &&
        !progress_state.all_provider_transient_outages? &&
        escalation_confirmed?(issue)
    end

    # A scanner decision can be delayed behind a system recovery dismissal.
    # Re-read durable progress before restoring the hold so current-head review
    # recovery cannot be overwritten by that stale decision.
    # @spec PR-ESCALATION-032
    def failure_streak_still_holds?(project, issue, current_head_sha:)
      return true if draft_originated?(issue, issue.pr_review_phase)
      return false if project.pr_escalation_limits_suspended?
      return true if current_head_sha.blank?

      progress_state = PullRequests::ProgressState.call(
        project:,
        issue:,
        current_head_sha:,
        require_current_head_review: true
      )
      progress_state.consecutive_unsuccessful_automatic_runs.positive? ||
        progress_state.last_meaningful_progress_run_id.blank?
    end

    # Re-validates the scan-confirmation gate at escalation time. The count is
    # advanced once per scan by ScanPaidPrsActivity#update_stuck_confirmation!,
    # so it reflects how many active scans confirmed the stuck state — never
    # inflated by Paid downtime.
    def escalation_confirmed?(issue)
      issue.stuck_confirmation_count.to_i >= Activities::ScanPaidPrsActivity::REQUIRED_STUCK_CONFIRMATIONS
    end

    def record_noop_decision(project, issue, reason:, phase_before:)
      logger.info(
        message: "pr_review.skip_stale_escalation",
        issue_id: issue.id,
        pr_number: issue.github_number,
        reason: reason
      )

      OrchestrationDecision.record(
        project: project,
        issue: issue,
        decision_point: "mark_escalated",
        action: "escalate",
        status: "noop",
        signals: {
          trigger: "escalate_to_owner",
          reason: reason,
          phase_before: phase_before
        },
        result: {
          updated: false,
          phase: issue.pr_review_phase
        }
      )
    end

    # This activity only writes paid-escalated and paid-ready (removing the
    # latter when present). An unrelated catalog problem elsewhere — e.g. a
    # colliding priority label or a stale paid-auto-released description the
    # sync can't update — must not block every escalation; only bail out when
    # the labels this activity actually touches failed to sync, so the PR
    # never looks escalated locally without a dismissible control label on
    # GitHub. +paid-ready+ is a blocking dependency only when the issue
    # currently has that label — a draft PR with no ready label can be
    # escalated safely even if +paid-ready+ failed to sync, since the
    # activity does not need to remove a label it would never write.
    # @spec GH-LABELS-005
    def ensure_standard_labels(project, issue)
      result = Projects::EnsureStandardLabels.call(project: project)
      return true unless result.any_errors?

      blocking_labels = [ PAID_ESCALATED_LABEL ]
      if issue.has_label?(MarkPrReadyActivity::PAID_READY_LABEL)
        blocking_labels << MarkPrReadyActivity::PAID_READY_LABEL
      end

      blocking_errors = result.errors.select { |error| blocking_labels.include?(error[:name]) }

      logger.warn(
        message: "pr_review.escalation_label_sync_failed",
        project_id: project.id,
        issue_id: issue.id,
        pr_number: issue.github_number,
        failed_labels: result.errors.map { |error| error[:name] },
        blocking: blocking_errors.any?
      )
      blocking_errors.empty?
    end

    # The labels the pull request carried before the escalation was applied:
    # the local label array has already dropped paid-ready by the time the
    # remote write happens.
    def remove_ready_label(client, project, issue, labels)
      label = MarkPrReadyActivity::PAID_READY_LABEL
      return unless labels.include?(label)

      client.remove_label_from_issue(project.full_name, issue.github_number, label)
    rescue GithubClient::Error => e
      logger.warn(
        message: "pr_review.remove_ready_label_failed",
        issue_id: issue.id,
        pr_number: issue.github_number,
        error: e.message
      )
    end

    def escalated_labels(issue)
      updated_labels = issue.labels - [ MarkPrReadyActivity::PAID_READY_LABEL ]
      updated_labels << PAID_ESCALATED_LABEL unless updated_labels.include?(PAID_ESCALATED_LABEL)
      updated_labels
    end

    # Best-effort dedupe: skips posting if COMMENT_MARKER is found in the most
    # recent 100 comments. On very long-lived PRs with 100+ comments after the
    # escalation note, a retry could post a duplicate. Acceptable because
    # escalation is rare and full pagination would waste API rate limit.
    def post_escalation_comment(client, project, issue, reason, reason_key:, phase_before:)
      return if escalation_comment_exists?(client, project, issue)

      body = build_escalation_comment(reason, project, issue, reason_key:, phase_before:)
      client.add_comment(project.full_name, issue.github_number, body)
    rescue GithubClient::Error => e
      logger.warn(
        message: "pr_review.escalation_comment_failed",
        issue_id: issue.id,
        pr_number: issue.github_number,
        error: e.message
      )
    end

    # Checks the most recent 100 comments for an existing escalation note.
    # On fetch failure, returns false so we fall through to attempt posting.
    def escalation_comment_exists?(client, project, issue)
      comments = client.recent_issue_comments(project.full_name, issue.github_number)
      exists = comments.any? { |c| c.respond_to?(:body) && c.body&.include?(COMMENT_MARKER) }

      if exists
        logger.info(
          message: "pr_review.escalation_comment_exists",
          issue_id: issue.id,
          pr_number: issue.github_number
        )
      end

      exists
    rescue GithubClient::Error => e
      logger.warn(
        message: "pr_review.fetch_escalation_comments_failed",
        issue_id: issue.id,
        pr_number: issue.github_number,
        error: e.message
      )
      false
    end

    def build_escalation_comment(reason, project, issue, reason_key:, phase_before:)
      reason = default_reason(project, issue, phase_before:) if reason.blank?
      owner = project.owner_reviewer_login

      lines = [ COMMENT_MARKER, "**Escalation Note**", "" ]
      lines << "This has been escalated because #{reason}."
      lines << "@#{owner} — manual review is required." if owner.present?
      lines << ""
      lines << "**How to resolve:**"
      lines << "- **Approve** this PR to allow auto-merge (if enabled)"
      lines.concat(escalation_resolution_steps(reason_key))
      lines << ""
      lines << "Auto-continue follow-ups are paused until the escalation is dismissed."
      lines.join("\n")
    end

    def escalation_resolution_steps(reason_key)
      if reason_key == Issue::PR_ESCALATION_REASON_PR_AUTO_CONTINUE_TOKEN_LIMIT
        return [
          "- **Raise `Max PR Auto-Continue Tokens`** in project settings to resume automatic follow-ups",
          "- **Remove the `paid-escalated` label** after raising the limit to let automation try again"
        ]
      end

      # An awaiting_approval escalation is an unanswered human gate, not an
      # agent failure: the generic steps below ("remove the label", "convert
      # to draft") describe how to restart a failing agent and would be
      # actively misleading here. Re-approval both clears the escalation and
      # lets auto-merge complete — no label surgery.
      # @spec PR-ESCALATION-026
      if reason_key == Issue::PR_ESCALATION_REASON_AWAITING_APPROVAL
        return [
          "- **Approve (or re-approve) this PR** — approval clears this escalation and lets auto-merge finish on the next scan"
        ]
      end

      [
        "- **Remove the `paid-escalated` label** to dismiss escalation and let automation try again",
        "- **Convert to draft** on GitHub to restart the automated review cycle"
      ]
    end

    def default_reason(project, issue, phase_before: nil)
      limit = if draft_originated?(issue, phase_before)
        project.max_draft_review_rounds
      else
        project.max_pr_followup_runs
      end

      "the automatic PR failure limit " \
        "(#{limit} consecutive unsuccessful runs) " \
        "has been reached without meaningful progress and the PR requires human intervention"
    end

    # Resolves the durable, machine-readable escalation reason. Prefers the
    # explicit key threaded through the escalation payload by the scanner, which
    # classifies the cause from structured lifecycle signals rather than prose.
    # Falls back to inferring the key from the human-facing reason text only for
    # escalations enqueued before the key was threaded (older workflow histories
    # carry the prose but no key).
    def resolve_escalation_reason(input)
      key = input[:reason_key]
      return key if Issue::PR_ESCALATION_REASONS.include?(key)

      infer_reason_key_from_text(input[:reason])
    end

    # Legacy fallback: infer the reason key by matching the human-facing reason
    # text. Only used for in-flight escalations that predate explicit reason-key
    # threading; new escalations always carry an explicit key.
    def infer_reason_key_from_text(reason)
      if reason&.include?("consecutive provider/infrastructure failures")
        return Issue::PR_ESCALATION_REASON_OPERATIONAL_FAILURES
      end
      return Issue::PR_ESCALATION_REASON_REVIEW_GOAL_RETRY_LIMIT if reason&.start_with?("Review-goal retry budget exhausted")
      return Issue::PR_ESCALATION_REASON_PR_AUTO_CONTINUE_TOKEN_LIMIT if reason&.include?("PR auto-continue token limit")

      Issue::PR_ESCALATION_REASON_FAILURE_STREAK
    end

    def draft_originated?(issue, phase_before)
      return phase_before.in?(%w[draft restarted]) if phase_before.present?
      return issue.draft_phase? if issue.respond_to?(:draft_phase?)

      issue.pr_review_phase.in?(%w[draft restarted])
    end
  end
end
