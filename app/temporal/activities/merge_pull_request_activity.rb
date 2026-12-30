# frozen_string_literal: true

module Activities
  # Merges a pull request using the project's configured merge method.
  # Idempotent: checks if the PR is already merged before attempting.
  # Updates the issue's pr_review_phase to "merged" on success.
  # Handles expected merge failures gracefully so the poll loop can
  # continue and re-scan later.
  #
  # Merge execution is routed through the repository provider
  # ({Automation::Providers::RepositoryProvider#merge_pull_request}) so
  # the activity is provider-agnostic — only the provider layer talks
  # to the source-control host.
  class MergePullRequestActivity < BaseActivity
    activity_name "MergePullRequest"

    PAID_AUTO_MERGED_LABEL = "paid-auto-merged"
    PAID_ESCALATED_LABEL = Issue::ESCALATED_LABEL
    AUTO_MERGE_COMMENT = "This PR was automatically merged by paid's auto-merge feature."
    MERGE_PERMISSION_COMMENT_MARKER = "<!-- paid: merge-permission-rejection -->"

    def execute(input)
      @effective_credential_mode = nil
      @merged_commit_sha = nil
      project = Project.find(input[:project_id])
      pr_number = input[:pr_number]
      issue = Issue.find(input[:issue_id])

      unless auto_merge_enabled_for?(project, issue)
        logger.info(
          message: "pr_review.auto_merge_disabled",
          project_id: project.id,
          pr_number: pr_number
        )
        record_attempt(
          project,
          issue,
          status: "skipped",
          reason_code: AutoMergeAttempts::Record::REASON_AUTO_MERGE_DISABLED,
          message: "Auto-merge is not enabled for this project.",
          credential_mode: AutoMergeAttempt.primary_credential_mode(project)
        )
        return { merged: false, skipped: true, pr_number: pr_number }
      end

      if issue.auto_merge_skipped?
        return auto_merge_skipped_result(project, issue, pr_number)
      end

      return held_for_review_result(project, issue, pr_number) if issue.held_for_review?
      technical_stop = technical_merge_blocked_result(project, issue, pr_number)
      return technical_stop if technical_stop

      # Delegated merge boundary: merging is how delegated delivery work
      # closes. A bounded merge authorization that fails its recheck must
      # not execute; the failure routes to one focused Inbox decision.
      # @spec PROJECT-DELEGATION-004
      merge_recheck = Automation::DelegatedActionAdmission.call(
        project: project,
        issue: issue,
        action: "merge",
        boundary: :closeout,
        trigger: :automatic
      )
      if merge_recheck&.blocked?
        logger.info(
          message: "pr_review.delegated_boundary_blocked",
          project_id: project.id,
          pr_number: pr_number,
          boundary: merge_recheck.boundary,
          reasons: merge_recheck.reasons.map(&:to_s)
        )
        record_attempt(
          project,
          issue,
          status: "blocked",
          reason_code: AutoMergeAttempts::Record::REASON_DELEGATED_BOUNDARY_BLOCKED,
          message: "Delegated merge authorization failed its boundary recheck " \
                   "(#{merge_recheck.reasons.join(", ")}); a focused Inbox decision is waiting.",
          credential_mode: AutoMergeAttempt.primary_credential_mode(project)
        )
        return { merged: false, skipped: true, pr_number: pr_number }
      end

      provider = Automation::Providers::Resolver.repository_for(project)
      repo = project.full_name

      # Scoped to the pre-merge fetch (which lazily resolves the GitHub
      # client): a missing/expired credential raises here, before
      # attempt_merge's own rescue is reached. Without this the activity
      # failed with no diagnostic trail. The rescue must NOT span the
      # post-merge block below, or a provider error after a successful merge
      # would report merged: false and re-scan an already-merged PR.
      pr_data = begin
        provider.fetch_pull_request(repo: repo, number: pr_number)
      rescue Automation::Providers::RepositoryProvider::ProviderError => e
        logger.warn(
          message: "pr_review.merge_provider_error",
          project_id: project.id,
          pr_number: pr_number,
          error: e.message
        )
        return { merged: false, error: e.message, pr_number: pr_number }
      end

      issue.reload
      return auto_merge_skipped_result(project, issue, pr_number) if auto_merge_skipped_after_fetch?(issue, pr_data)
      return held_for_review_result(project, issue, pr_number) if held_for_review_after_fetch?(issue, pr_data)

      # @spec PARTIAL-CLOSEOUT-050
      # Publish a current-head, fail-closed source reference before the merge
      # request. A failed GitHub body update is actionable and must not leave a
      # stale `Closes` reference racing the merge endpoint.
      closeout_refresh = refresh_source_closure(project, issue, pr_data)
      return closeout_refresh if closeout_refresh.is_a?(Hash)
      pr_data = refetch_after_source_closure_update(provider, project, issue, pr_number, pr_data, closeout_refresh)
      return pr_data if pr_data.is_a?(Hash)

      merged = if pr_data.merged
        logger.info(
          message: "pr_review.already_merged",
          project_id: project.id,
          pr_number: pr_number
        )
        true
      elsif (blocker = intent_conformance_blocker(project, issue, pr_data))
        logger.info(
          message: "pr_review.intent_conformance_blocked",
          project_id: project.id,
          pr_number: pr_number,
          reason_code: blocker.reason_code
        )
        record_attempt(
          project,
          issue,
          status: "blocked",
          reason_code: AutoMergeAttempts::Record::REASON_INTENT_CONFORMANCE_BLOCKED,
          message: blocker.message,
          credential_mode: AutoMergeAttempt.primary_credential_mode(project)
        )
        return { merged: false, skipped: true, pr_number: pr_number }
      elsif !issue.merge_permission_retry_due?
        # A prior attempt hit a permanent GitHub App permission rejection
        # (e.g. missing `workflows` permission). Keep fetching the PR so we can
        # observe an out-of-band merge and clear the blocked state promptly, but
        # skip the expensive merge retry itself until the cooldown elapses.
        logger.info(
          message: "pr_review.merge_permission_cooldown",
          project_id: project.id,
          pr_number: pr_number
        )
        record_attempt(
          project,
          issue,
          status: "skipped",
          reason_code: AutoMergeAttempts::Record::REASON_MERGE_PERMISSION_COOLDOWN,
          message: "Auto-merge is waiting for the merge-permission cooldown window to elapse.",
          credential_mode: AutoMergeAttempt.primary_credential_mode(project)
        )
        return { merged: false, skipped: true, pr_number: pr_number }
      else
        return conflict_repair_scope_blocked_result(project, issue, pr_number) unless conflict_repair_scope_allowed?(project, issue, pr_data)

        attempt_merge(provider, project, issue, pr_data)
      end

      if merged
        had_escalated_label = issue.has_label?(PAID_ESCALATED_LABEL)
        # Clear any prior merge-permission rejection recorded on this issue —
        # otherwise the "Merge Blocked" indicator keeps showing on an already-
        # merged PR until the next full GitHub sync updates github_state.
        issue.update!(
          pr_review_phase: "merged",
          labels: issue.labels - [ PAID_ESCALATED_LABEL ],
          merge_permission_rejected_at: nil,
          merge_permission_rejection_reason: nil
        )
        IssueMergeSubscriptions::Deliver.call(issue: issue, event: :merged)
        Automation::DelegatedActionAdmission.complete_at_exclusive_stop(issue: issue, phase: Automation::Phases::MERGE)
        Automation::DelegatedActionAdmission.complete_at_exclusive_stop(
          issue: issue, phase: Automation::Phases::RELEASE_DEPLOYMENT
        )
        # A merge resolves any prior escalation; strip the stale label so the
        # closed PR isn't left flagged as escalated.
        remove_escalated_label(provider, project, repo, pr_number) if had_escalated_label
        # Only label and comment on PRs that this activity actually merged —
        # already-merged PRs may have been merged manually by a human.
        unless pr_data.merged
          add_auto_merge_label(provider, project, repo, pr_number)
          add_merge_comment(provider, project, repo, pr_number)
        end
        record_attempt(project, issue, status: "merged", credential_mode: effective_credential_mode(project)) unless pr_data.merged
        CloseoutVerifications::ObserveMerge.call(source_pr: issue, merge_commit_sha: observed_merge_sha(pr_data))
      end

      { merged: merged, pr_number: pr_number }
    end

    private

    # @spec INTENT-MERGE-GUARD-001 @spec INTENT-MERGE-GUARD-002
    # @spec INTENT-MERGE-GUARD-003 @spec INTENT-MERGE-GUARD-004
    # @spec INTENT-MERGE-GUARD-005 @spec INTENT-MERGE-GUARD-006
    # @spec INTENT-MERGE-GUARD-007 @spec INTENT-MERGE-GUARD-008
    # Re-verifies PR head, approved design revision, and verdict identity
    # against current data (not the scan-time snapshot that decided to
    # attempt this merge), so a push or design amendment after scanning
    # cannot bypass the gate (RDR-067 §Merge enforcement and race safety).
    def intent_conformance_blocker(project, issue, pr_data)
      IntentConformance::VerifyAtMerge.call(project: project, issue: issue, pr_head_sha: pr_data.head_sha)
    end

    # @spec AUTO-MERGE-010
    def conflict_repair_scope_allowed?(project, issue, pr_data)
      @conflict_repair_scope_gate = PullRequests::ConflictRepairScopeGate.call(
        project:, issue:, head_sha: pr_data.head_sha, integration_base_sha: pr_data.base_sha
      )
      @conflict_repair_scope_gate.allowed?
    end

    def conflict_repair_scope_blocked_result(project, issue, pr_number)
      gate = @conflict_repair_scope_gate
      logger.info(
        message: "pr_review.conflict_repair_scope_blocked",
        project_id: project.id,
        pr_number: pr_number,
        reason_code: gate.reason_code,
        agent_run_id: gate.agent_run_id
      )
      record_attempt(
        project,
        issue,
        status: "blocked",
        reason_code: AutoMergeAttempt::REASON_CONFLICT_REPAIR_SCOPE_UNRESOLVED,
        message: "Automatic conflict-repair scope for the current HEAD is unresolved; complete the bounded repair assessment before retrying auto-merge.",
        credential_mode: AutoMergeAttempt.primary_credential_mode(project)
      )
      { merged: false, skipped: true, pr_number: pr_number }
    end

    def refresh_source_closure(project, issue, pr_data)
      PullRequests::RefreshSourceClosure.call(pull_request: issue, pull_request_data: pr_data, client: -> { project.client })
    rescue GithubClient::Error => error
      logger.warn(
        message: "pr_review.source_closure_refresh_failed",
        project_id: project.id,
        pr_number: issue.github_number,
        error: error.message
      )
      record_attempt(
        project, issue, status: "blocked", reason_code: AutoMergeAttempt::REASON_SOURCE_CLOSURE_REFRESH_FAILED,
        message: "Source closeout reference could not be refreshed; retry after GitHub is available.",
        credential_mode: AutoMergeAttempt.primary_credential_mode(project)
      )
      { merged: false, skipped: true, pr_number: issue.github_number }
    end

    def refetch_after_source_closure_update(provider, project, issue, pr_number, pr_data, refresh)
      return pr_data unless refresh.evaluated

      current = provider.fetch_pull_request(repo: project.full_name, number: pr_number)
      return current if current.head_sha == pr_data.head_sha

      PullRequests::RefreshSourceClosure.call(
        pull_request: issue,
        pull_request_data: current,
        client: -> { project.client }
      )
      { merged: false, skipped: true, pr_number: }
    rescue Automation::Providers::RepositoryProvider::ProviderError, GithubClient::Error => error
      logger.warn(
        message: "pr_review.source_closure_recheck_failed",
        project_id: project.id,
        pr_number: pr_number,
        error: error.message
      )
      record_attempt(
        project, issue, status: "blocked", reason_code: AutoMergeAttempt::REASON_SOURCE_CLOSURE_REFRESH_FAILED,
        message: "Source closeout reference could not be rechecked; retry after GitHub is available.",
        credential_mode: AutoMergeAttempt.primary_credential_mode(project)
      )
      { merged: false, skipped: true, pr_number: }
    end

    # @spec AUTO-MERGE-008 — a trusted PR activation label (paid-auto-merge)
    # enables auto-merge for that pull request even when the project-level
    # setting is off; paid-in-full alone does not.
    #
    # Upstream mode (#4078) overrides both paths: an upstream PR is never
    # merged, not even via activation label. @spec UPSTREAM-GATE-002
    # @spec AUTOMATION-PHASES-002
    def auto_merge_enabled_for?(project, issue)
      Automation::FeatureActivation.pull_request_feature_enabled?(
        project:, pull_request: issue, feature: "auto_merge"
      )
    end

    # @spec MAIN-CI-012
    def attempt_merge(provider, project, issue, pr_data)
      return false if technical_merge_blocked_result(project, issue, pr_data.number)

      config = Automation::Configuration::AutoMerge.from_project(project)

      result = provider.merge_pull_request(
        repo: project.full_name,
        number: pr_data.number,
        method: config.merge_method.to_sym,
        expected_head_sha: pr_data.head_sha
      )
      logger.info(
        message: "pr_review.merged",
        project_id: project.id,
        pr_number: pr_data.number,
        merge_method: config.merge_method
      )
      @merged_commit_sha = result.sha if result.merged && result.respond_to?(:sha)
      result.merged
    rescue Automation::Providers::RepositoryProvider::TechnicalMergeBlocked => e
      record_attempt(project, issue, status: "blocked", reason_code: AutoMergeAttempt::REASON_TECHNICAL_MERGE_BLOCKED,
        message: e.message, credential_mode: AutoMergeAttempt.primary_credential_mode(project))
      false
    rescue Automation::Providers::RepositoryProvider::ProviderError => e
      logger.warn(
        message: "pr_review.merge_failed_expected",
        project_id: project.id,
        pr_number: pr_data.number,
        error: e.message
      )
      handle_merge_failure(project, issue, pr_data, config, e.message)
    end

    # The merge endpoint returns the authoritative SHA for Paid's own merge;
    # an already-merged PR is observed from the fetched provider payload.
    def observed_merge_sha(pr_data)
      @merged_commit_sha.presence || (pr_data.merge_commit_sha if pr_data.respond_to?(:merge_commit_sha))
    end

    # @spec AUTO-MERGE-009
    def auto_merge_skipped_result(project, issue, pr_number)
      logger.info(
        message: "pr_review.auto_merge_skipped_by_label",
        project_id: project.id,
        pr_number: pr_number,
        label: Automation::Strategies::AutoMerge::SKIP_AUTO_MERGE_LABEL
      )
      record_attempt(
        project,
        issue,
        status: "skipped",
        reason_code: AutoMergeAttempts::Record::REASON_SKIP_LABEL,
        message: "Auto-merge skipped because the PR has the #{Automation::Strategies::AutoMerge::SKIP_AUTO_MERGE_LABEL} label.",
        credential_mode: AutoMergeAttempt.primary_credential_mode(project)
      )
      { merged: false, skipped: true, pr_number: pr_number }
    end

    # @spec LABEL-CONTROL-004
    def auto_merge_skipped_after_fetch?(issue, pr_data)
      return issue.skip_auto_merge if issue.local_control_state?

      pr_data.labels.include?(Automation::Strategies::AutoMerge::SKIP_AUTO_MERGE_LABEL)
    end

    # @spec LABEL-CONTROL-004
    def held_for_review_after_fetch?(issue, pr_data)
      return issue.hold_for_review if issue.local_control_state?

      pr_data.labels.include?(Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL)
    end

    # @spec AUTO-MERGE-012
    def technical_merge_blocked_result(project, issue, pr_number)
      return unless PullRequests::TechnicalMergeBlockers.blocked?(issue.reload)

      record_attempt(project, issue, status: "blocked",
        reason_code: AutoMergeAttempt::REASON_TECHNICAL_MERGE_BLOCKED,
        message: "Paid has unresolved technical work; no human approval is requested.",
        credential_mode: AutoMergeAttempt.primary_credential_mode(project))
      { merged: false, skipped: true, technical_blocked: true, pr_number: }
    end

    # @spec AUTO-MERGE-009
    def held_for_review_result(project, issue, pr_number)
      logger.info(
        message: "pr_review.auto_merge_held_for_review",
        project_id: project.id,
        pr_number: pr_number,
        label: Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL
      )
      record_attempt(
        project,
        issue,
        status: "skipped",
        reason_code: AutoMergeAttempts::Record::REASON_HOLD_FOR_REVIEW,
        message: "Auto-merge skipped because the PR is held for human review.",
        credential_mode: AutoMergeAttempt.primary_credential_mode(project)
      )
      { merged: false, skipped: true, pr_number: pr_number }
    end

    def handle_merge_failure(project, issue, pr_data, config, message)
      return false unless permission_rejection?(message)

      fallback_merged = attempt_merge_with_pat_fallback(project, pr_data, config)
      return true if fallback_merged == :merged
      return false if fallback_merged == :technical_blocked

      if fallback_merged == :retryable_failure
        issue.record_merge_permission_rejection!(reason: message)
        record_attempt(
          project,
          issue,
          status: "blocked",
          reason_code: AutoMergeAttempts::Record::REASON_MISSING_WORKFLOWS_PERMISSION,
          message: message,
          credential_mode: AutoMergeAttempt::CREDENTIAL_MODE_PAT_FALLBACK
        )
        return false
      end

      handle_merge_permission_rejection(
        project,
        issue,
        pr_data.number,
        message,
        fallback_attempted: fallback_merged == :permission_rejected
      )
      false
    end

    def permission_rejection?(message)
      AgentRun::PUSH_PERMISSION_REJECTION_KEYWORDS.any? { |keyword| message.to_s.include?(keyword) }
    end

    # Retries the merge with the project's PAT push-fallback credential when
    # the App installation token lacks a permission the merge needs (same
    # class of rejection the push retry already handles — see
    # Project#git_push_pat_fallback_configured?). Returns:
    # - :not_configured when fallback isn't configured
    # - :merged when the retry succeeds
    # - :permission_rejected when the fallback hit the same terminal rejection
    # - :retryable_failure for transient or non-permission fallback failures
    def attempt_merge_with_pat_fallback(project, pr_data, config)
      issue = project.issues.find_by!(github_number: pr_data.number, is_pull_request: true)
      return :technical_blocked if technical_merge_blocked_result(project, issue, pr_data.number)

      client = project.git_push_fallback_client
      return :not_configured unless client

      fallback_provider = Automation::Providers::Github::RepositoryProvider.new(project, client: client)
      result = fallback_provider.merge_pull_request(
        repo: project.full_name,
        number: pr_data.number,
        method: config.merge_method.to_sym,
        expected_head_sha: pr_data.head_sha
      )
      logger.info(
        message: "pr_review.merged_with_pat_fallback",
        project_id: project.id,
        pr_number: pr_data.number
      )
      if result.merged
        @effective_credential_mode = AutoMergeAttempt::CREDENTIAL_MODE_PAT_FALLBACK
        @merged_commit_sha = result.sha if result.respond_to?(:sha)
      end
      result.merged ? :merged : :retryable_failure
    rescue Automation::Providers::RepositoryProvider::ProviderError => e
      logger.warn(
        message: "pr_review.merge_pat_fallback_failed",
        project_id: project.id,
        pr_number: pr_data.number,
        error: e.message
      )
      permission_rejection?(e.message) ? :permission_rejected : :retryable_failure
    end

    def handle_merge_permission_rejection(project, issue, pr_number, message, fallback_attempted:)
      issue.record_merge_permission_rejection!(reason: message)
      record_attempt(
        project,
        issue,
        status: "blocked",
        reason_code: AutoMergeAttempts::Record::REASON_MISSING_WORKFLOWS_PERMISSION,
        message: message,
        credential_mode: fallback_attempted ? AutoMergeAttempt::CREDENTIAL_MODE_PAT_FALLBACK : AutoMergeAttempt.primary_credential_mode(project)
      )
      post_merge_permission_comment(project, issue, pr_number, fallback_attempted:)
    end

    def post_merge_permission_comment(project, issue, pr_number, fallback_attempted:)
      AutoMergeAttempts::PostPermissionComment.call(
        project: project,
        pr_number: pr_number,
        marker: MERGE_PERMISSION_COMMENT_MARKER,
        title: "**Auto-merge blocked: missing GitHub App permission**",
        intro: "Paid could not merge this PR because the GitHub App installation token " \
          "lacks a permission needed for a change under `.github/workflows/` " \
          "(most commonly the `workflows` permission). This is permanent until " \
          "the App's permissions change, so Paid will keep checking periodically " \
          "rather than retrying every cycle.",
        fallback_attempted: fallback_attempted,
        logger: logger,
        log_component: "github_integration"
      )
    end

    def record_attempt(project, issue, **attributes)
      AutoMergeAttempts::Record.call(project: project, issue: issue, actor_path: AutoMergeAttempts::Record::ACTOR_REVIEW_AUTO_MERGE, **attributes)
    end

    def effective_credential_mode(project)
      @effective_credential_mode || AutoMergeAttempt.primary_credential_mode(project)
    end

    def add_auto_merge_label(provider, project, repo, pr_number)
      Projects::EnsureStandardLabels.call_best_effort(project: project, logger: logger)
      provider.add_labels(repo: repo, number: pr_number, labels: [ PAID_AUTO_MERGED_LABEL ])
    rescue Automation::Providers::RepositoryProvider::ProviderError => e
      logger.warn(
        message: "pr_review.add_label_failed",
        project_id: project.id,
        pr_number: pr_number,
        error: e.message
      )
    end

    def remove_escalated_label(provider, project, repo, pr_number)
      provider.remove_label(repo: repo, number: pr_number, label: PAID_ESCALATED_LABEL)
    rescue Automation::Providers::RepositoryProvider::ProviderError => e
      logger.warn(
        message: "pr_review.remove_escalated_label_failed",
        project_id: project.id,
        pr_number: pr_number,
        error: e.message
      )
    end

    def add_merge_comment(provider, project, repo, pr_number)
      provider.add_comment(repo: repo, number: pr_number, body: AUTO_MERGE_COMMENT)
    rescue Automation::Providers::RepositoryProvider::ProviderError => e
      logger.warn(
        message: "pr_review.add_comment_failed",
        project_id: project.id,
        pr_number: pr_number,
        error: e.message
      )
    end
  end
end
