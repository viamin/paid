# frozen_string_literal: true

module Activities
  # Scans open pull requests with the automation label for signals
  # that require follow-up agent work. Runs after FetchIssuesActivity in
  # the GitHubPollWorkflow poll cycle.
  #
  # Phase-aware routing:
  #   - draft: All signals (CI, review bots, human reviews). All followups
  #     count toward max_draft_review_rounds to prevent infinite loops.
  #   - ready: Owner approval takes precedence and may trigger auto-merge;
  #     other signals (CI, review bots, human reviews, labels, merge conflicts)
  #     are only considered while awaiting owner approval.
  #   - escalated: Same signal handling as ready, but no auto-merge
  #   - merged: No scanning
  #
  # Returns a list of PRs needing follow-up with trigger reasons.
  class ScanPaidPrsActivity < BaseActivity
    include Automation::LabelPolicy

    activity_name "ScanPaidPrs"

    PR_PAGE_SIZE = 10
    UNFETCHED_READY_SIGNAL = Object.new.freeze

    MIN_COMMENT_LENGTH = 20
    CI_ACTION_DISPATCH_GRACE_PERIOD = 2.minutes
    DEFAULT_CONSECUTIVE_UNSUCCESSFUL_PR_RUNS = 3
    # Escalation requires the stuck state to persist across this many scan
    # cycles, not a wall-clock duration. Scans only run while Paid is active,
    # so an outage (which produces no scans) can never advance the count and
    # drive a false escalation. The first eligible scan records the observation;
    # each subsequent confirming scan that still finds the PR stuck increments
    # the count until it reaches this threshold.
    REQUIRED_STUCK_CONFIRMATIONS = 2
    # Floor for re-scanning a PR even when GitHub's `updated_at` has not
    # advanced. `updated_at` does not bump for check-run state changes,
    # unanswered bot review requests, or review-goal retry timers — without
    # a time ceiling, PRs waiting on those signals are skipped indefinitely.
    SCAN_STALENESS_MULTIPLIER = 3
    DEPENDENCY_UPDATE_BOT_AUTHORS = Project::DEPENDENCY_UPDATE_BOT_AUTHORS
    DEPENDABOT_AUTO_MERGE_AUTHORS = DependabotAutoMergeJob::DEPENDABOT_AUTHORS
    REVIEW_BOT_CLEAN_PATTERN = RunnerSupport::REVIEW_BOT_CLEAN_PATTERN
    # Body-only review bots (currently Codex) signal "no findings" by posting
    # an *issue comment* — not a review — with text like
    # "Codex Review: Didn't find any major issues. Hooray!" Match the
    # distinctive phrase rather than the prefix so we are robust to minor
    # wording changes.
    BODY_ONLY_BOT_CLEAN_COMMENT_PATTERN = /didn'?t find any (?:major )?issues/i

    # paid_agent clean reviews include a machine-readable HTML marker in the
    # review body. Once the dedicated paid-code-reviewer bot is registered in
    # PROVIDER_BOT_USERNAMES, we can safely key off both author identity and
    # the marker without matching human-authored text.
    PAID_REVIEW_CLEAN_MARKER = Github::ReviewMarker::CLEAN_REVIEW_MARKER
    PAID_ESCALATED_LABEL = Issue::ESCALATED_LABEL
    TDD_TESTS_READY_FOR_REVIEW_LABEL = Projects::EnsureStandardLabels::LABEL_DEFINITIONS
      .dig(:tdd_test_review, :name)
      .freeze
    TDD_TESTS_APPROVED_LABEL = Projects::EnsureStandardLabels::LABEL_DEFINITIONS
      .dig(:tdd_tests_approved, :name)
      .freeze
    TDD_TEST_CHANGES_REQUESTED_LABEL = Projects::EnsureStandardLabels::LABEL_DEFINITIONS
      .dig(:tdd_test_changes_requested, :name)
      .freeze
    # Owner-approved contract recovery reconciles an obsolete capability stop
    # but never grants another implementation attempt (TDD-PR-011); it holds the
    # PR for the normal purpose-bound review gate while retaining later findings.
    TDD_OWNER_APPROVED_CONTRACT_HELD_TRIGGER = "tdd_owner_approved_contract_held"
    # GitHub truncates a comparison at COMPARE_FILE_LIMIT (300) files; request the
    # largest complete listing so a large but legitimate frozen contract still
    # reconciles instead of silently retaining the obsolete capability stop. A
    # compared range of 300+ files remains a known GitHub-imposed exclusion.
    OWNER_APPROVED_CONTRACT_COMPARE_MAX_FILES = GithubClient::COMPARE_FILE_LIMIT - 1
    TRIGGER_TO_FOCUS = {
      "actionable_labels" => "label_action",
      "changes_requested" => "review_feedback",
      "ci_failure" => "ci_fix",
      "conversation_comments" => "conversation",
      "merge_conflicts" => "merge_conflict",
      "page_load_regression" => "performance_regression",
      "paid_agent_review_pending" => "review_feedback",
      "review_bot_comments" => "review_feedback",
      "review_bot_review_pending" => "review_feedback",
      "review_bot_threads" => "review_feedback",
      "review_goal_retry" => "review_feedback",
      "standalone_review_feedback" => "review_feedback",
      "review_threads" => "review_feedback"
    }.freeze
    FOCUS_RESOLUTION_ATTRIBUTION_FOCUSES = %w[
      ci_fix
      review_feedback
      merge_conflict
      conversation
      performance_regression
      issue_implementation
      label_action
    ].freeze
    # Focuses whose PR prompt actually includes the conversation section (the
    # same rule as Prompts::BuildForPr#include_section?): the conversation
    # focus scopes to it, while the unscoped general and label_action focuses
    # include every applicable section. A no-change run with any other focus
    # never saw the conversation comments and must not consume them.
    CONVERSATION_SCOPE_FOCUSES = %w[
      conversation
      general
      label_action
    ].freeze
    FOCUS_PRIORITY = %w[
      merge_conflict
      ci_fix
      review_feedback
      conversation
      performance_regression
      issue_implementation
      label_action
    ].freeze

    # Triggers that bypass the paid_agent_review_pending hard gate.
    # merge_conflicts cannot be deferred — a review of code with conflicts
    # isn't meaningful, and leaving it suppressed lets the PR loop indefinitely
    # while reviews keep failing on un-mergeable code (#2324).
    PASS_THROUGH_TRIGGER_TYPES = %w[merge_conflicts].freeze

    # @spec TEMPORAL-ORCHESTRATION-025
    def execute(input)
      # Temporal shares a registered activity instance between concurrent tasks.
      if Temporalio::Activity::Context.current_or_nil
        return dup.execute_scan(input)
      end

      execute_scan(input)
    end

    protected

    # @spec TEMPORAL-ORCHESTRATION-036
    def execute_scan(input)
      # Replace the map on the task-local copy; dup may inherit an earlier map.
      @pull_request_collectors = {}
      @pr_progress_states = {}
      @failure_streak_recovery_states = {}
      @failure_streak_feedback_states = {}
      @live_pr_states = {}
      @review_environment_recoveries = {}
      @check_run_results = {}
      @observed_reviews = {}
      @label_applied_at_cache = {}
      # Per-scan caches must be reset each execute: bin/temporal_worker builds
      # activity instances once at boot and the temporalio SDK invokes execute
      # on the same instance for every task, so a memo without a reset outlives
      # the pass. A stale "not dismissed" verdict would keep re-adding the
      # label after the owner genuinely removed it, reintroducing the silent
      # no-op the escalated-phase-as-hold was meant to fix.
      @escalation_label_removals = {}
      # Same rationale as @escalation_label_removals above: a snapshot staged
      # for an issue in one pass must not be persisted on the next pass if the
      # current pass never reached `stage_auto_merge_snapshot` for it.
      @auto_merge_snapshots = {}
      @auto_merge_head_shas = {}
      @auto_merge_approval_evidences = {}

      project_id = input[:project_id]
      project = Project.find_by(id: project_id)
      return { prs_to_trigger: [], automation_results: [], project_missing: true } unless project
      unless pr_scanning_enabled?(project, paginated: input[:paginated])
        return { prs_to_trigger: [], automation_results: [] }
      end
      return { prs_to_trigger: [], automation_results: [] } if project.account.tenant_setting&.auto_continue? == false

      client = if project.respond_to?(:client)
        project.client
      else
        project.github_token&.client
      end
      return { prs_to_trigger: [], automation_results: [], credential_missing: true } unless client
      paid_prs = []
      pr_issue_ids = []
      page = {}
      scanned_count = 0
      unchanged_count = 0
      prs_to_trigger = []
      automation_results = []
      pending_review_states = []
      progress_states = []
      scanned_issues = []
      rate_budget_exhausted = false
      with_periodic_heartbeat("scan_paid_prs", project_id: project_id) do
        page = pr_scan_page(project, input)
        paid_prs = page.fetch(:prs)
        pr_issue_ids = paid_prs.map(&:id)
        scanned_prs = paid_prs.reject { |issue| issue.paused? || merged_issue?(issue) }
        blocked_reviews = pre_start_review_stops(project, scanned_prs)
        scanned_prs.each_with_index do |issue, index|
          heartbeat("scan_paid_prs.pr", project_id: project_id, issue_id: issue.id, pr_number: issue.github_number, index: index, total: scanned_prs.size)

          if upstream_conflict_scan?(project)
            result = scan_merge_conflict_only(project, client, issue)
            if result && result != :skipped
              scanned_count += 1
              scanned_issues << issue
              collect_scan_result(issue, result, prs_to_trigger, automation_results, lifecycle: nil)
            else
              unchanged_count += 1
            end
            next
          end

          if skip_unchanged_pr?(project, issue)
            if merge_conflict_rescan_needed?(project, issue)
              result = scan_merge_conflict_only(project, client, issue)
              if result && result != :skipped
                scanned_count += 1
                scanned_issues << issue
                pending_review_states << pending_review_state(issue, result)
                progress_states << serialized_pr_progress_state(project, issue)
                collect_scan_result(issue, result, prs_to_trigger, automation_results,
                  lifecycle: build_lifecycle_signals(project, issue))
                next
              end
            end
            unchanged_count += 1
            next
          end

          result = scan_pr(project, client, issue, pre_start_stop: blocked_reviews.include?(issue.github_number))
          apply_head_resolution_to_progress_state!(project, issue, result)
          lifecycle_signals = build_lifecycle_signals(project, issue)
          if result == :skipped
            record_delivery_observation(issue, outcome: "incomplete")
            next
          end
          scanned_count += 1
          scanned_issues << issue unless review_environment_waiting?(result)
          pending_review_states << pending_review_state(issue, result)
          progress_states << serialized_pr_progress_state(project, issue)
          collect_scan_result(issue, result, prs_to_trigger, automation_results, lifecycle: lifecycle_signals)
        rescue Temporalio::Error::ApplicationError, GithubClient::RateLimitError => e
          raise unless e.is_a?(GithubClient::RateLimitError) || e.type == "RateLimit"

          rate_budget_exhausted = true
          pr_issue_ids -= scanned_prs.drop(index).map(&:id)
          logger.warn(
            message: "pr_scanner.rate_budget_exhausted_mid_scan",
            project_id: project_id,
            prs_collected: automation_results.size,
            prs_remaining: scanned_prs.size - index - 1
          )
          break
        end
      end

      # Persist diagnostics without acknowledging delivery of actionable work:
      # the activity completion can be lost after this transaction commits.
      # A retry must rediscover it until normal lifecycle state observes the
      # durable effect and the strategy returns no work.
      persist_page_scan_metadata(scanned_issues, Time.current,
        actionable_issue_ids: automation_results.pluck(:issue_id))

      logger.info(
        message: "pr_scanner.scan_complete",
        project_id: project_id,
        prs_found: paid_prs.size,
        prs_scanned: scanned_count,
        prs_skipped_unchanged: unchanged_count,
        prs_triggered: automation_results.size
      )

      {
        prs_to_trigger: prs_to_trigger,
        automation_results: automation_results,
        pr_issue_ids: pr_issue_ids,
        pending_review_states: pending_review_states.compact,
        pr_progress_states: progress_states,
        rate_budget_exhausted: rate_budget_exhausted,
        next_cursor: rate_budget_exhausted ? nil : page[:next_cursor]
      }
    rescue GithubClient::RateLimitError => e
      raise Temporalio::Error::ApplicationError.new(
        e.message,
        type: "RateLimit"
      )
    rescue GithubClient::AuthenticationError => e
      logger.error(
        message: "pr_scanner.auth_error",
        project_id: project_id,
        error: e.message
      )
      raise Temporalio::Error::ApplicationError.new(
        "GitHub authentication failed for project #{project_id}: #{e.message}",
        type: "AuthError"
      )
    end

    private

    def pr_scanning_enabled?(project, paginated: false)
      return upstream_conflict_scan_enabled?(project) if upstream_conflict_scan?(project)

      # Upstream mode (#4078): no PR follow-up scanning at all — CI signals,
      # bot/human review signals, label triggers, owner-approval auto-merge,
      # escalation, and draft-review budgets all ride on this scan, and none
      # of them may act on the upstream repository or on PRs opened in it.
      # The conflict-only exception above is safe because it only queues work
      # on the fork-owned PR head branch (#4082).
      # @spec UPSTREAM-GATE-002 UPSTREAM-GATE-006
      return false unless project.upstream_feature_enabled?(:auto_scan_prs)

      # Paged discovery checks feature authority only for the bounded candidate set.
      return true if paginated

      return true if Automation::FeatureActivation.any_pull_request_feature_enabled?(project:, feature: "auto_scan_prs")
      return true if Automation::FeatureActivation.any_pull_request_feature_enabled?(project:, feature: "auto_merge")
      return true if Automation::FeatureActivation.any_pull_request_feature_enabled?(project:, feature: "auto_fix_merge_conflicts")

      false
    end

    def upstream_conflict_scan?(project)
      project.upstream_pr_target?
    end

    def upstream_conflict_scan_enabled?(project)
      project.upstream_feature_enabled?(:auto_scan_prs)
      project.auto_fix_merge_conflicts?
    end

    def collect_scan_result(issue, result, prs_to_trigger, automation_results, lifecycle:)
      # @spec AUTO-MERGE-015
      observed = live_pr_states[issue.id]
      if observed && observed[:pr_data]&.mergeable != false && lifecycle && !lifecycle.values_at(:operational_failure_breaker,
          :failure_streak_limit_reached, :pr_auto_continue_token_limit_reached, :active_run_exists).any?
        recovery = ConflictRepairs::AutomaticScopeRecovery.call(project: issue.project, issue:,
          head_sha: observed[:head_sha], base_sha: observed[:base_sha])
        if recovery
          record_delivery_observation(issue, outcome: "scope_reassessment")
          return
        end
      end

      coordinator = Automation::StrategyCoordinator.new(project: issue.project)
      scan_outcome = coordinator.evaluate_pull_request_scan(record: issue, scan: result, lifecycle:)

      payload = scan_outcome.to_h
      decisions = payload.fetch(:decisions)
      park = repeated_repair_park(issue, observed, decisions)
      if park
        scan_outcome = remaining_repair_scan(coordinator, issue, result, lifecycle, park)
        if scan_outcome
          payload = scan_outcome.to_h
          decisions = payload.fetch(:decisions)
        else
          decisions = decisions.reject { |decision| decision[:type].in?(%w[queue_create_pr_run record_pr_followup]) }
          payload = payload.merge(decisions:)
        end
      end
      if scan_outcome&.legacy_trigger
        prs_to_trigger << scan_outcome.legacy_trigger
      end

      record_delivery_observation(issue, outcome: park ? "repair_parked" : "evaluated",
        decisions: decisions.pluck(:type), triggers: result.is_a?(Hash) ? Array(result[:triggers]).pluck(:type) : [], park:)
      automation_results << payload unless decisions.all? { |decision| decision[:type] == "noop" }
    end

    # @spec AUTO-MERGE-025
    def remaining_repair_scan(coordinator, issue, result, lifecycle, park)
      return unless park[:reason] == "ci_no_changes"

      remaining = result[:triggers].reject { |trigger| trigger[:type] == "ci_failure" }
      return if remaining.empty?

      scan = result.merge(triggers: remaining, focus: focus_for(issue.project, remaining))
      return if scan[:focus] == "ci_fix"

      coordinator.evaluate_pull_request_scan(record: issue, scan:, lifecycle:)
    end

    def repeated_repair_park(issue, observed, decisions)
      coding_decision = decisions.find { |decision| decision[:type] == "queue_create_pr_run" }
      return unless observed && coding_decision

      PullRequests::RepeatedRepairFailure.call(issue:, head_sha: observed[:head_sha],
        focus: coding_decision[:focus] || "general",
        ci_evidence: coding_decision.dig(:focus_evidence, :ci_repair_evidence))
    end

    def record_delivery_observation(issue, outcome:, decisions: [], triggers: [], park: nil)
      observed = live_pr_states[issue.id] || { head_sha: issue.last_scanned_head_sha }
      return if observed[:head_sha].blank?

      head_sha = observed[:head_sha]
      checks = check_run_results[[ issue.project_id, issue.github_number, head_sha, observed[:draft] ]]
      reviews = observed_reviews[issue.id]
      snapshot = auto_merge_snapshots[issue.id]
      retry_receipt = issue.ci_retry_receipt
      details = {
        phase: issue.pr_review_phase,
        decisions: decisions.sort,
        triggers: triggers.compact.uniq.sort,
        blockers: Array(snapshot&.fetch("failed", nil)).filter_map { |blocker| blocker["reason_code"] }.sort,
        checks_status: checks.nil? ? "unobserved" : delivery_checks_status(checks),
        ci_rerun: retry_receipt&.fetch("head_sha", nil) == head_sha ? retry_receipt.slice("runs", "requested_at") : nil,
        ci_started_at: Array(checks).filter_map { |check| check[:started_at]&.to_s }.min,
        ci_completed_at: checks.present? && !checks_pending?(checks) ? checks.filter_map { |check| check[:completed_at]&.to_s }.max : nil,
        review_at: Array(reviews).select { |review| review[:commit_id] == head_sha }
          .filter_map { |review| review[:submitted_at]&.to_s }.max,
        repair_park: park
      }.compact
      DeliveryTelemetry::RecordPullRequestObservation.call(issue:, head_sha:, outcome:, details:)
    end

    def delivery_checks_status(checks)
      return "pending" if checks_pending?(checks)

      all_checks_green?(checks) ? "green" : "blocked"
    end

    def build_lifecycle_signals(project, issue)
      # Advance the scan-confirmation counter before evaluating the breakers so
      # the gates below reflect this scan's observation. Mutated exactly here,
      # once per PR per scan attempt. ScanPaidPrsActivity re-runs wholesale on a
      # Temporal retry (max_attempts: 3); that can advance the count one extra
      # time for PRs already processed before the failure — an accepted, rare
      # edge case consistent with the scanner's other per-scan writes (e.g.
      # last_pr_scan_at), which at worst escalates a stuck PR one cycle early.
      update_stuck_confirmation!(project, issue)

      progress_state = pr_progress_state(project, issue)
      op_breaker = operational_failure_breaker?(project, issue, progress_state)
      no_progress_stuck = no_progress_stuck?(project, issue, progress_state)
      failure_limit = failure_streak_limit_reached?(project, issue, progress_state)
      retry_escalation = review_goal_retry_limit_requires_escalation?(project, issue, progress_state:)
      token_limit_budget = pr_auto_continue_token_limit_budget(project, issue)
      token_limit_breach = pr_auto_continue_token_limit_breach(project, issue, budget: token_limit_budget)

      reason, reason_key = if op_breaker
        [ operational_failure_reason, Issue::PR_ESCALATION_REASON_OPERATIONAL_FAILURES ]
      elsif token_limit_breach
        [ token_limit_breach[:reason], Issue::PR_ESCALATION_REASON_PR_AUTO_CONTINUE_TOKEN_LIMIT ]
      elsif no_progress_stuck && retry_escalation
        [ review_goal_retry_escalation_reason(project, issue, progress_state:), Issue::PR_ESCALATION_REASON_REVIEW_GOAL_RETRY_LIMIT ]
      elsif no_progress_stuck && failure_limit
        [ failure_streak_reason(project, issue, progress_state), Issue::PR_ESCALATION_REASON_FAILURE_STREAK ]
      end

      {
        issue_id: issue.id,
        pr_number: issue.github_number,
        phase: issue.pr_review_phase,
        active_run_exists: active_run_exists?(project, issue),
        operational_failure_breaker: op_breaker,
        pr_auto_continue_token_limit_reached: token_limit_breach.present?,
        pr_auto_continue_tokens_used: token_limit_budget[:used],
        pr_auto_continue_token_limit: token_limit_budget[:limit],
        pr_auto_continue_token_limit_remaining: token_limit_budget[:remaining],
        no_progress_stuck: no_progress_stuck,
        failure_streak_limit_reached: failure_limit,
        review_goal_retry_limit_requires_escalation: retry_escalation,
        owner_reviewer_login: project.owner_reviewer_login,
        escalation_reason: reason,
        escalation_reason_key: reason_key,
        current_head_sha: live_pr_states.dig(issue.id, :head_sha),
        consecutive_unsuccessful_automatic_runs: progress_state.consecutive_unsuccessful_automatic_runs,
        consecutive_operational_failures: progress_state.consecutive_operational_failures,
        last_meaningful_progress_at: progress_state.last_meaningful_progress_at,
        draft: live_pr_draft_state(issue) { issue.pr_review_phase.in?(%w[draft restarted]) }
      }
    end

    def live_pr_draft_state(issue)
      return yield unless live_pr_states.key?(issue.id)

      live_pr_states.dig(issue.id, :draft)
    end

    def live_pr_states
      @live_pr_states ||= {}
    end

    def pending_review_state(issue, result)
      return unless result.is_a?(Hash)

      trigger = Array(result[:triggers]).find do |entry|
        entry[:type] == "review_bot_review_pending" &&
          !entry[:data_incomplete] &&
          (entry[:request_login].present? || Array(entry[:request_logins]).any?)
      end

      {
        issue_id: issue.id,
        pending_review: trigger.present?,
        requested_bot: trigger&.dig(:request_login) || Array(trigger&.dig(:request_logins)).first,
        pr_phase: issue.pr_review_phase
      }.compact
    end

    def pr_scan_page(project, input)
      return { prs: find_paid_prs(project) } unless input[:paginated]

      candidates = pr_scan_candidate_scope(project)
      candidates = scannable_prs_scope(project, candidates, verify_parent_trust: false) unless upstream_conflict_scan?(project)
      through_issue_id = input[:through_issue_id] || candidates.maximum(:id)
      candidate_ids = candidates.where("issues.id > ? AND issues.id <= ?", input[:after_issue_id].to_i, through_issue_id.to_i)
        .order(:id).limit(PR_PAGE_SIZE + 1).pluck(:id)
      page_ids = candidate_ids.first(PR_PAGE_SIZE)
      next_cursor = { after_issue_id: page_ids.last, through_issue_id: through_issue_id } if candidate_ids.size > PR_PAGE_SIZE

      {
        prs: find_paid_prs(project, candidate_prs: candidates.where(id: page_ids), verify_features: true).sort_by(&:id),
        next_cursor: next_cursor
      }
    end

    def pr_scan_candidate_scope(project)
      return upstream_conflict_fix_prs(project) if upstream_conflict_scan?(project)

      project.issues
        .pull_requests_only
        .local_repository
        .auto_continue_active
        .where(github_state: "open")
    end

    # @spec PR-ESCALATION-003 @spec LABEL-CONTROL-007
    def find_paid_prs(project, candidate_prs: pr_scan_candidate_scope(project), verify_features: false)
      return candidate_prs if upstream_conflict_scan?(project)

      scannable_prs = scannable_prs_scope(project, candidate_prs)

      trusted_creator_logins = trusted_creator_logins_for(project)
      trusted_prs = if trusted_creator_logins.any?
        scannable_prs.where("LOWER(github_creator_login) IN (?)", trusted_creator_logins).to_a
      else
        []
      end
      untrusted_prs = if trusted_creator_logins.any?
        scannable_prs.where("LOWER(github_creator_login) NOT IN (?)", trusted_creator_logins)
      else
        scannable_prs
      end

      prs = trusted_prs + untrusted_prs.select { |issue| authorized_for_automation_scan?(project, issue) }
      return prs unless verify_features || Automation::RolloutGuard.enabled?(project)

      prs.select { |issue| phase_authorized_for_scan?(project, issue) }
    end

    def scannable_prs_scope(project, candidate_prs, verify_parent_trust: true)
      labeled_prs = activation_scannable_prs(project, candidate_prs, verify_parent_trust:)
      dependabot_prs = if project.auto_merge_dependabot?
        dependabot_auto_merge_prs(candidate_prs)
      else
        candidate_prs.none
      end
      labeled_prs.or(dependabot_prs)
    end

    # The project prefilter may be admitted by one grant. It must not then
    # scan another PR whose phase has no standing or work-scoped authority.
    # @spec AUTOMATION-PHASES-006 @spec AUTOMATION-PHASES-007
    def phase_authorized_for_scan?(project, issue)
      return true if %w[auto_scan_prs auto_fix_merge_conflicts].any? do |feature|
        Automation::FeatureActivation.pull_request_feature_enabled?(project:, pull_request: issue, feature:)
      end

      return true if Automation::FeatureActivation.human_pull_request_auto_merge_enabled?(project:, pull_request: issue)

      project.auto_merge_dependabot? && DEPENDABOT_AUTO_MERGE_AUTHORS.include?(issue.github_creator_login.to_s.downcase) &&
        Automation::FeatureActivation.phase_authorized?(project:, capability: "auto_merge", work_item: issue)
    end

    # @spec UPSTREAM-GATE-006
    def upstream_conflict_fix_prs(project)
      project.issues
        .pull_requests_only
        .where(source: Issue::UPSTREAM_PULL_REQUEST_SOURCE)
        .auto_continue_active
        .where(github_state: "open")
    end

    # @spec AUTOMATION-ACTIVATION-003 @spec AUTO-MERGE-008 LABEL-CONTROL-006
    # @spec LABEL-CONTROL-007 — Ignored-mode projects use Paid-local PR and
    # parent activation state together with Paid-run linkage, never labels.
    def activation_scannable_prs(project, candidate_prs, verify_parent_trust: true)
      if project.label_integration_mode == "ignored"
        return ignored_mode_scannable_prs(project, candidate_prs) if project.auto_scan_prs

        return candidate_prs.none
      end

      if project.auto_scan_prs
        return candidate_prs.where("labels @> ?", [ project.automation_label_name ].to_json)
      end

      labels = [
        project.feature_activation_label_for("auto_scan_prs"),
        project.feature_activation_label_for("auto_merge"),
        project.feature_activation_label_for("auto_fix_merge_conflicts")
      ].compact.uniq
      return candidate_prs.none if labels.empty?

      labels.reduce(candidate_prs.none) do |scope, label|
        scope.or(candidate_prs.where("labels @> ?", [ label ].to_json))
      end.or(candidate_prs.where(parent_issue_id: catchall_parent_issue_ids(project, candidate_prs, verify_trust: verify_parent_trust)))
    end

    # Explicit PR activation admits externally opened PRs. A paid-activated
    # parent admits its child PRs, and Paid-run linkage preserves existing
    # generated-PR scanning. Explicit deactivation wins over all three paths.
    # @spec LABEL-CONTROL-007
    def ignored_mode_scannable_prs(project, candidate_prs)
      activated_parent_ids = project.issues.paid_activated.select(:id)
      activated_prs = candidate_prs.paid_activated
      parent_activated_prs = candidate_prs.where(parent_issue_id: activated_parent_ids)

      paid_linked_scannable_prs(project, candidate_prs)
        .or(activated_prs)
        .or(parent_activated_prs)
        .where("issues.paid_activation_state IS NULL OR issues.paid_activation_state != ?", "deactivated")
    end

    # Scoped to PRs a Paid agent run already linked back to the project.
    # A parent_issue_id alone is user-declared GitHub content and is not
    # Paid-work evidence; parent-linked PRs are instead admitted by the
    # separately scoped paid-activated-parent path above. An agent run's
    # pull_request_number is stamped when the PR is published, so a just-
    # published PR is in scope before sync arrives.
    # @spec LABEL-CONTROL-007
    def paid_linked_scannable_prs(project, candidate_prs)
      agent_run_pr_numbers = AgentRun
        .where(project_id: project.id)
        .where.not(pull_request_number: nil)
        .select(:pull_request_number)

      candidate_prs.where(
        "issues.github_number IN (?)",
        agent_run_pr_numbers
      )
    end

    def dependabot_auto_merge_prs(candidate_prs)
      candidate_prs.where("LOWER(github_creator_login) IN (?)", DEPENDABOT_AUTO_MERGE_AUTHORS.map(&:downcase))
    end

    # @spec LABEL-CONTROL-007 — A local activation is an authorized operator
    # decision. Parent activation carries that decision to its child PRs.
    def authorized_for_automation_scan?(project, issue)
      return true if project.trusted_github_author?(issue.github_creator_login)
      return true if dependency_update_bot_author?(issue.github_creator_login)

      if project.paid_local_activation?
        return true if issue.paid_activated?
        return true if trusted_issue_catchall_for_pr?(project, issue)

        Rails.logger.warn(
          message: "pr_scanner.untrusted_pr_blocked",
          project_id: project.id,
          issue_id: issue.id,
          pr_number: issue.github_number,
          creator: issue.github_creator_login,
          reason: "ignored_mode_untrusted_author"
        )
        return false
      end

      # Setting-on projects build their scan set from the automation label, so
      # a trusted-added automation label must still authorize an untrusted
      # creator there — activation labels are additive-only (#3804 rule 3) and
      # must never become a requirement. Setting-off projects never reach this
      # check with an automation-only-labeled PR: their scan set comes from
      # activation labels (or the catchall parent) alone.
      return true if issue.has_label?(project.automation_label_name) &&
        trusted_user_added_label?(project, issue, project.automation_label_name)
      return true if trusted_pr_activation?(project, issue)
      return true if trusted_issue_catchall_for_pr?(project, issue)

      Rails.logger.warn(
        message: "pr_scanner.untrusted_pr_blocked",
        project_id: project.id,
        issue_id: issue.id,
        pr_number: issue.github_number,
        creator: issue.github_creator_login,
        label: project.feature_activation_label_for("auto_scan_prs")
      )
      false
    end

    # @spec AUTOMATION-ACTIVATION-006
    def trusted_pr_activation?(project, issue)
      return false if project.paid_local_activation?

      %w[auto_scan_prs auto_merge auto_fix_merge_conflicts].any? do |feature|
        label = project.feature_activation_label_for(feature)
        label.present? && issue.has_label?(label) && trusted_user_added_label?(project, issue, label)
      end
    end

    # @spec AUTOMATION-ACTIVATION-003 @spec AUTOMATION-ACTIVATION-006
    # @spec LABEL-CONTROL-007 — In ignored mode the catchall label has no
    # analog on parent issues; the activation signal is paid_activation_state.
    def trusted_issue_catchall_for_pr?(project, issue)
      parent_issue = issue.parent_issue
      return false unless parent_issue

      if project.paid_local_activation?
        return parent_issue.paid_activated?
      end

      label = project.feature_activation_label_for("paid_in_full")
      label.present? && parent_issue.has_label?(label) && trusted_user_added_label?(project, parent_issue, label)
    end

    # Label pre-filter happens in SQL (jsonb containment, like the rest of
    # this file) so only labeled issues are loaded and trust-checked — each
    # surviving issue costs one issue-events GitHub API call. We restrict
    # candidates to parents referenced by open candidate PRs because the
    # consumer (`parent_issue_id: ids` against candidate_prs) cannot return
    # PRs whose parent isn't in the candidate set, and a project-wide scan
    # grows unboundedly with every paid-in-full issue ever labeled —
    # crashing GitHub rate limits on setting-off projects with history.
    def catchall_parent_issue_ids(project, candidate_prs, verify_trust: true)
      label = project.feature_activation_label_for("paid_in_full")
      return project.issues.none.select(:id) unless label.present?

      referenced_ids = candidate_prs.where.not(parent_issue_id: nil).select(:parent_issue_id)
      parents = project.issues
        .where(is_pull_request: false, id: referenced_ids)
        .where("labels @> ?", [ label ].to_json)
      return parents.select(:id) unless verify_trust

      parents.select { |issue| trusted_user_added_label?(project, issue, label) }.map(&:id)
    end

    def trusted_creator_logins_for(project)
      project.trusted_github_author_logins
    end

    def merged_issue?(issue)
      return issue.merged_phase? if issue.respond_to?(:merged_phase?)

      issue.respond_to?(:pr_review_phase) && issue.pr_review_phase == "merged"
    end

    # @spec REVIEW-RESULT-005
    # Select the latest admission before filtering by outcome. A new head
    # alone cannot restore the review environment.
    def pre_start_review_stops(project, issues)
      reviews = project.agent_runs.where(goal: "review", source_pull_request_number: issues.map(&:github_number))
      unless project.review_enabled? && project.review_method_enabled?("paid_agent")
        dedicated = issues.select do |issue|
          tdd_test_review_pr?(issue) &&
            Automation::FeatureActivation.issue_tdd_mode(project:, issue: issue.parent_issue || issue) == "non_strict"
        end
        return Set.new if dedicated.empty?

        reviews = reviews.where(source_pull_request_number: dedicated.map(&:github_number))
          .where("external_metadata ->> 'tdd_review_purpose' = ?", AgentRun::TDD_TEST_REVIEW_PURPOSE)
      end

      reviews
        .select("DISTINCT ON (source_pull_request_number) source_pull_request_number, status, review_execution_diagnostics")
        .order(:source_pull_request_number, created_at: :desc, id: :desc)
        .filter_map do |run|
          run.source_pull_request_number if Reviews::EnvironmentBlockedRuns.pre_start_failure?(run)
        end.to_set
    end

    # @spec REVIEW-RESULT-005
    def pre_start_review_stop(project, client, issue, pr_data)
      checks = fetch_check_runs(client, project, pr_data)
      threads = fetch_unresolved_threads(client, project, issue)
      triggers = [ { type: "review_environment_unavailable", details: "Review container unavailable before execution" } ]
      triggers.concat(ci_failure_triggers_with_retry(checks || [], client:, project:, issue:))
      triggers.concat(check_merge_conflicts(project, issue, pr_data))
      triggers.concat(human_review_thread_triggers(project, threads))
      triggers.concat(review_bot_thread_triggers(threads, allowed_bot_logins: allowed_review_bot_logins(project)))
      draft_trigger_payload(issue, triggers)
    end

    def scan_pr(project, client, issue, pre_start_stop:)
      record_focus_resolution(project, client, issue)

      backfill_review_goal_retry_reset_at!(issue)

      check_rate_budget!(client)
      pr_data = fetch_pr_data(client, project, issue)
      return :skipped if pr_data.nil?

      head_sha = pr_head_sha(pr_data)
      return :skipped if head_sha.blank?

      head_updated_at = pr_head_commit_timestamp(client, project, issue, pr_data)
      live_pr_states[issue.id] = {
        draft: pr_data.draft == true,
        head_sha: head_sha,
        base_sha: pr_data.respond_to?(:base) ? pr_base_sha(pr_data) : nil,
        head_updated_at: head_updated_at,
        pr_data: pr_data
      }
      return pre_start_review_stop(project, client, issue, pr_data) if pre_start_stop

      # @spec CONTAINER-RUNTIME-081
      if ReviewDependencyImages::AutomaticSelection.unavailable_at_head?(project: project,
        pr_number: issue.github_number, head_sha: head_sha)
        triggers = review_environment_recovery_triggers(project, issue, client)
        triggers = [ { type: "review_environment_unavailable", details: "Recorded review environment unavailable" } ] if triggers.empty?
        return { issue_id: issue.id, pr_number: issue.github_number, phase: issue.pr_review_phase,
                 focus: "review_feedback", triggers: triggers }
      end
      # @spec INTENT-CONFORMANCE-010
      IntentConformance::ScheduleReview.call(project: project, issue: issue, pr_head_sha: head_sha)

      progress_state = pr_progress_state(
        project,
        issue,
        current_head_sha: head_sha,
        current_head_updated_at: head_updated_at
      )

      retry_needed = review_goal_retry_needed?(project, issue, progress_state:)

      retry_trigger = nil
      if retry_needed
        failed_count = review_goal_consecutive_failure_count(project, issue, progress_state:)
        max_retries = review_goal_max_retries(project)
        retry_trigger = {
          type: "review_goal_retry",
          details: "Retrying failed review-goal run (attempt #{failed_count + 1}/#{max_retries})"
        }
        retry_purpose = review_goal_retry_purpose(project, issue, progress_state:) if tdd_test_review_pr?(issue)
        retry_trigger[:tdd_review_purpose] = retry_purpose if retry_purpose.present?
      end

      result = case issue.pr_review_phase
      when "draft", "restarted"
        if maybe_advance_to_ready(project, issue, pr_data)
          scan_ready_pr(project, client, issue, pr_data: pr_data)
        else
          scan_draft_pr(project, client, issue, pr_data: pr_data)
        end
      when "ready"
        if maybe_restart_draft(project, issue, pr_data)
          scan_draft_pr(project, client, issue, pr_data: pr_data)
        elsif !pr_data.draft && issue.mark_pr_ready!(head_sha: head_sha, expected_phase: "ready")
          scan_ready_pr(project, client, issue, pr_data: pr_data)
        else
          retry_trigger = nil
        end
      when "escalated"
        if escalation_dismissed?(issue)
          # escalation_dismissed? and escalation_dismissal_details enforce the
          # same conditions against the same memoized progress state, so the
          # details lookup always returns a non-nil string here.
          dismissal_details = escalation_dismissal_details(issue, progress_state:)
          dismiss_escalation_trigger(issue,
            draft: pr_data.draft == true,
            details: dismissal_details,
            owner_initiated: escalation_label_removed_by_owner?(issue),
            recovery_evidence: failure_streak_recovery_evidence(issue))
        elsif maybe_restart_draft(project, issue, pr_data)
          scan_draft_pr(project, client, issue, pr_data: pr_data)
        else
          reapply_escalation_label_if_missing(project, client, issue)
          scan_escalated_pr(project, client, issue, pr_data: pr_data)
        end
      end

      result = merge_retry_trigger(result, retry_trigger, issue)
      defer_unchanged_review_feedback(project, client, issue, pr_data, result)
    end

    # @spec FOCUSED-RUN-014
    def defer_unchanged_review_feedback(project, client, issue, pr_data, result)
      return result unless result.is_a?(Hash)

      triggers = Array(result[:triggers])
      thread_types = %w[review_threads review_bot_threads]
      paired_types = thread_types + %w[review_bot_review_pending]
      retry_type = "review_goal_retry"
      return result unless triggers.any? { |trigger| thread_types.include?(trigger[:type]) }
      return result if triggers.any? do |trigger|
        trigger[:active_run] || !(paired_types + [ retry_type ]).include?(trigger[:type])
      end

      history = pr_run_history_scope(project, issue).where(goal: "create_pr", status: "no_output", error_message: "no_changes")
      paired_prompt = AgentRunPhase.where(phase_key: "prepare_pr_prompt", status: "completed")
        .where("agent_run_id = agent_runs.id").order(id: :desc).limit(1).select("metadata->'paired_pr_repair'")
      run = history.where(focus: %w[review_feedback general label_action])
        .or(history.where(focus: "ci_fix").where("(#{paired_prompt.to_sql}) IS NOT NULL"))
        .where("external_metadata -> ? IS NOT NULL", ReviewThreads::FollowupAssessment::KEY)
        .order(completed_at: :desc, id: :desc).first
      return result unless run

      state = run.external_metadata[ReviewThreads::FollowupAssessment::KEY]
      head_sha = pr_head_sha(pr_data)
      return result unless state.is_a?(Hash) && (state["head_sha"] == head_sha || state["status"] == "inconclusive")

      # The scanner's projected threads omit comment identities used by the digest.
      threads = client.review_threads(project.full_name, issue.github_number).reject { |thread| thread[:is_resolved] }
      return result unless ReviewThreads::FollowupAssessment.blocks?(state, head_sha: head_sha, threads: threads, project: project)

      independent = ci_failure_triggers_with_retry(fetch_check_runs(client, project, pr_data) || [],
        client: client, project: project, issue: issue)
      independent.concat(check_merge_conflicts(project, issue, pr_data))
      independent.concat(check_conversation_comments(client, project, issue, last_completed_run(project, issue), pr_data:))
      independent.concat(check_actionable_labels(project, issue))
      return result.merge(triggers: independent, focus: focus_for(project, independent)) if independent.any?

      retry_triggers = triggers.select { |trigger| trigger[:type] == retry_type }
      return result.merge(triggers: retry_triggers) if retry_triggers.any?

      evidence = ReviewThreads::FollowupAssessment.recovery_evidence(run)
      if evidence && evidence["head_sha"] == head_sha &&
          !ReviewThreads::FollowupAssessment.recovery_attempted?(pr_run_history_scope(project, issue), evidence)
        return result.merge(focus: "review_feedback", triggers: triggers.map do |trigger|
          next trigger unless thread_types.include?(trigger[:type])

          trigger.merge(evidence: { ReviewThreads::FollowupAssessment::RECOVERY_KEY => evidence })
        end)
      end

      logger.info(message: "pr_scanner.review_reconciliation_blocked", agent_run_id: run.id,
        issue_id: issue.id, head_sha: head_sha, reason: state["reason"],
        release_condition: state["release_condition"])
      # @spec FOCUSED-RUN-022
      if result[:phase] == "ready"
        technical = technical_followup_trigger(issue, pr_data:, checks: fetch_check_runs(client, project, pr_data))
        return result.merge(triggers: [ technical ], focus: focus_for(project, [ technical ])) if technical
      end
      :skipped
    end

    def merge_retry_trigger(result, retry_trigger, issue)
      return result unless retry_trigger
      return result if result == :skipped
      return result if issue.pr_review_phase == "escalated"

      if result.is_a?(Hash)
        result[:triggers] = [ retry_trigger ] + (result[:triggers] || [])
        result[:current_review_goal_retry_count] = issue.review_goal_retry_count
        result
      else
        {
          focus: focus_for(issue.project, [ retry_trigger ]),
          issue_id: issue.id,
          pr_number: issue.github_number,
          triggers: [ retry_trigger ],
          phase: issue.pr_review_phase,
          current_review_goal_retry_count: issue.review_goal_retry_count
        }
      end
    end

    def backfill_review_goal_retry_reset_at!(issue)
      return unless issue.pr_review_phase == "restarted"
      return if issue.review_goal_retry_reset_at.present?

      issue.update_columns(review_goal_retry_reset_at: Time.current)
      invalidate_pr_progress_state(issue)
    end

    MAX_CONSECUTIVE_OPERATIONAL_FAILURES = 3

    # --- Draft phase scanning ---

    def draft_review_limit_reached?(project, issue)
      return false unless issue.draft_phase?
      return false if project.max_draft_review_rounds.to_i <= 0

      issue.draft_review_count >= project.max_draft_review_rounds
    end

    def scan_draft_pr(project, client, issue, pr_data: nil)
      check_rate_budget!(client)

      if third_party_bot_author?(project, issue.github_creator_login)
        return scan_bot_authored_draft_pr(project, client, issue, pr_data: pr_data)
      end

      tdd_result = scan_tdd_draft_pr(project, client, issue, pr_data: pr_data)
      return tdd_result unless tdd_result == :not_applicable

      skip_comment_signals = project.max_draft_review_rounds.zero?
      unresolved_threads = nil
      human_triggers = []
      review_bot_triggers = []
      reviews = nil
      # Needed by check_review_bot_status for the body-only bot anti-loop
      # guard (e.g. Codex); also reused by comment/changes-requested checks
      # below when comment signals are not skipped.
      last_run = last_completed_run(project, issue)

      # Draft exit still requires an explicitly clean bot review even when
      # other draft comment signals are skipped.
      if skip_comment_signals
        reviews = fetch_reviews(client, project, issue)
        review_bot_triggers = check_review_bot_status(reviews, unresolved_threads,
          project: project, last_run: last_run, client: client, issue: issue)
      else
        # Fetch review threads first; only fetch full reviews when needed.
        unresolved_threads = fetch_unresolved_threads(client, project, issue)
        human_triggers = human_review_thread_triggers(project, unresolved_threads)

        if human_triggers.blank?
          reviews = fetch_reviews(client, project, issue)
          review_bot_triggers = check_review_bot_status(reviews, unresolved_threads,
            project: project, last_run: last_run, client: client, issue: issue)
        end
      end

      review_bot_triggers ||= []
      if project.address_all_bot_reviews?
        reviews ||= fetch_reviews(client, project, issue)
        unresolved_threads ||= fetch_unresolved_threads(client, project, issue)
        review_bot_triggers += check_non_enabled_bot_reviews(reviews, unresolved_threads,
          project: project, last_run: last_run, client: client, issue: issue)
      end

      # A parked assessment needs no additional round. Human feedback still
      # takes priority over the draft limit.
      if draft_review_limit_reached?(project, issue) && human_triggers.empty?
        return :skipped if parked_review_feedback?(project, client, issue, pr_data, review_bot_triggers)

        return escalate_trigger(issue)
      end

      # review_bot_review_pending gates draft advancement (the PR must have a
      # clean review-bot review before it can leave draft).
      # paid_agent_review_pending is normally a non-blocking sidecar that
      # signals the workflow to start a review run without preventing
      # ready_for_owner.  However, when paid_agent is the *only* enabled
      # review method there is no other bot that can gate draft exit, so
      # paid_agent_review_pending must block advancement just like
      # review_bot_review_pending does for copilot/codex.
      paid_agent_sole_reviewer = Reviews::BlockingMethodsComplete.paid_agent_sole_review_method?(project)
      pending_triggers = (review_bot_triggers || []).select { |t| t[:type] == "review_bot_review_pending" }
      sidecar_triggers = (review_bot_triggers || []).select { |t| t[:type] == "paid_agent_review_pending" }

      if paid_agent_sole_reviewer && sidecar_triggers.any?
        pending_triggers.concat(sidecar_triggers)
        sidecar_triggers = []
      end

      blocking_triggers = (review_bot_triggers || []).reject { |t|
        t[:type] == "review_bot_review_pending" || t[:type] == "paid_agent_review_pending"
      }
      paid_agent_rounds_exhausted = reviews && paid_agent_review_rounds_exhausted?(project, reviews, issue)

      # A clean final paid_agent review should still allow the PR to advance.
      # Only escalate when the latest blocking review is from paid_agent and the
      # configured round budget means another review cycle cannot be requested.
      # In mixed-method projects, non-paid_agent bot triggers (e.g. Copilot
      # unresolved-thread triggers) must not cause escalation — those bots can
      # still make progress within their own review cycle.  Skip escalation
      # when any trigger carries data_incomplete (thread data unavailable due
      # to a transient API failure or the skip-comment path).
      data_incomplete = (review_bot_triggers || []).any? { |t| t[:data_incomplete] }
      if paid_agent_rounds_exhausted && !data_incomplete && paid_agent_is_latest_blocker?(project, reviews, pending_triggers, blocking_triggers)
        return escalate_trigger(issue, reason: paid_agent_limit_reason(project))
      end

      all_triggers = blocking_triggers + (human_triggers || [])
      environment_only_stop = all_triggers.all? { |trigger| trigger[:type] == "review_environment_unavailable" }

      # An environment limitation is not repair work and must not hide failing CI.
      if environment_only_stop
        pr_data ||= fetch_pr_data(client, project, issue)
        checks = fetch_check_runs(client, project, pr_data)
        ci_triggers = ci_failure_triggers_with_retry(checks || [], client: client, project: project, issue: issue)
        all_triggers.concat(ci_triggers)
      end

      # Repair conflicts when a limited review cannot advance the draft, or
      # when a previously ready PR has restarted its review cycle (#2324).
      environment_blocked = blocking_triggers.any? { |trigger| trigger[:type] == "review_environment_unavailable" }
      if issue.pr_review_phase == "restarted" || environment_blocked
        pr_data ||= fetch_pr_data(client, project, issue)
        all_triggers.concat(check_merge_conflicts(project, issue, pr_data))
      end

      # Look for actionable comments even when the only signal is a limited review.
      if !skip_comment_signals && environment_only_stop
        all_triggers.concat(check_conversation_comments(client, project, issue, last_run, pr_data:))

        # Fall back to review bodies when no actionable signal was found.
        if all_triggers.all? { |trigger| trigger[:type] == "review_environment_unavailable" }
          reviews ||= fetch_reviews(client, project, issue)
          all_triggers.concat(standalone_review_feedback_from_reviews(project, reviews, last_run, issue: issue, client: client))
        end

        if all_triggers.all? { |trigger| trigger[:type] == "review_environment_unavailable" }
          reviews ||= fetch_reviews(client, project, issue)
          all_triggers.concat(changes_requested_from_reviews(project, reviews, last_run))
        end
      end

      if all_triggers.empty?
        # If we couldn't fetch PR data, don't prematurely advance the phase.
        # Return :skipped so the caller knows the scan was incomplete and
        # should not update last_pr_scan_at.
        return :skipped if pr_data.nil?
        return :skipped if reviews.nil?

        # A draft PR is only ready to leave draft after the latest review-bot
        # review is explicitly clean. Resolved threads alone are not enough.
        if pending_triggers.any?
          triggers = pending_triggers + sidecar_triggers
          log_triggers(project, issue, triggers)
          return draft_trigger_payload(issue, triggers)
        end

        # Auto-advance when checks were fetched successfully and all known
        # conclusions are green. Repositories with no CI checks should still
        # leave draft after a clean review; nil means the check fetch failed
        # and we must fail closed instead of guessing.
        if !checks.nil? && all_checks_green?(checks)
          # Check non-bot review gates (manual reviewer, ci_action) before advancing.
          reviews ||= fetch_reviews(client, project, issue) # safety: reviews already fetched above
          gate_triggers = non_bot_review_gate_triggers(project, issue, pr_data, reviews, checks)
          if gate_triggers.any?
            all_pending = pending_triggers + sidecar_triggers + gate_triggers
            log_triggers(project, issue, all_pending)
            return draft_trigger_payload(issue, all_pending)
          end

          return ready_for_owner_trigger(issue, sidecar_triggers: sidecar_triggers)
        end

        # CI still pending or checks unavailable — treat as incomplete so
        # last_pr_scan_at is not advanced. GitHub does not bump PR
        # updated_at on check-run state changes, so advancing here would
        # permanently wedge the PR if CI finishes after this scan tick.
        return :skipped
      end

      # Hard gate: when a paid_agent review is pending for this PR, suppress
      # every other actionable trigger in this cycle. The review run locks
      # /workspace, so emitting blocking triggers alongside causes the
      # workflow to enqueue a create_pr follow-up that collides on the same
      # branch (WorktreeConflict). Other triggers (CI, comments, threads)
      # will be re-detected on the next scan after the review posts, when
      # the appropriate follow-up — informed by the new feedback — can run.
      #
      # Exception: merge_conflicts always passes through. A review of code
      # with merge conflicts can't produce meaningful feedback, and
      # suppressing it lets stuck-review loops keep pinning the PR (#2324).
      # The decision-level gate in Automation::Strategies::AutoReview routes
      # to create_pr only when the review isn't actively running, so the
      # workspace stays single-tenant.
      review_pending = pending_review_trigger(pending_triggers + sidecar_triggers)
      passthrough = pass_through_triggers(all_triggers)
      triggers =
        if review_pending
          log_review_pending_gate(project, issue, suppressed: all_triggers - passthrough)
          passthrough + pending_triggers + sidecar_triggers
        else
          all_triggers + pending_triggers + sidecar_triggers
        end

      log_triggers(project, issue, triggers)
      draft_trigger_payload(issue, triggers)
    end

    def scan_tdd_draft_pr(project, client, issue, pr_data: nil)
      tdd_mode = Automation::FeatureActivation.issue_tdd_mode(project:, issue: issue.parent_issue || issue)
      return :not_applicable unless tdd_mode.in?(%w[strict non_strict])
      return :not_applicable unless tdd_test_review_pr?(issue)

      record_strict_tdd_label_verdict_head!(project, issue, pr_head_sha(pr_data)) if tdd_mode == "strict"
      review_state = effective_tdd_review_state_for_current_revision(project, issue)

      if review_state == "approved"
        consumed = tdd_implementation_completed_for_current_revision?(project, issue)
        recovery = recover_approved_tdd_review_stop(project, client, issue, pr_data:, consumed:, tdd_mode:)
        return recovery if recovery
        return :not_applicable if consumed

        return tdd_followup_trigger(issue,
          type: "tdd_tests_approved",
          details: "Test review approved; implementation may begin")
      end

      return tdd_rejection_trigger(project, client, issue, tdd_mode:, pr_data:) if review_state == "changes_requested"

      return nil if tdd_mode == "strict"

      scan_non_strict_tdd_draft_pr(project, client, issue, pr_data: pr_data)
    end

    # @spec TDD-PR-010
    def recover_approved_tdd_review_stop(project, client, issue, pr_data:, consumed:, tdd_mode:)
      return unless PullRequests::TechnicalMergeBlockers.entries(issue).any? { |entry| entry["key"] == "tdd_review_capability" }

      head_sha = pr_head_sha(pr_data)
      reviews = fetch_reviews(client, project, issue) if head_sha.present?
      current_reviews = Array(reviews).select { |review| review[:commit_id] == head_sha }
      review, run = completed_tdd_test_contract_review(project, issue, current_reviews, include_manual: true)
      if review
        remaining = reconcile_verified_tdd_review_capability_stop(project, issue, review:, run:, pr_data:)
        return if remaining && remaining.none? { |entry| entry["key"] == "tdd_review_capability" }
      end
      return unless consumed

      if (conflicts = check_merge_conflicts(project, issue, pr_data)).any?
        return draft_trigger_payload(issue, conflicts)
      end

      if reviews && tdd_mode == "non_strict" && project.review_method_enabled?("paid_agent")
        pending = tdd_contract_review_pending(project, issue)
        return draft_trigger_payload(issue, pending) if pending.any?
      end

      independent = tdd_review_stop_independent_triggers(project, client, issue, pr_data:, reviews:)
      return draft_trigger_payload(issue, independent) if independent.any?

      tdd_followup_trigger(issue, type: "tdd_review_technical_stop",
        details: "Waiting for a verified test-contract review on the current PR head")
    end

    def tdd_review_stop_independent_triggers(project, client, issue, pr_data:, reviews:)
      conflicts = check_merge_conflicts(project, issue, pr_data)
      return conflicts if conflicts.any?

      threads = fetch_unresolved_threads(client, project, issue)
      human_feedback = human_review_thread_triggers(project, threads)
      return human_feedback if human_feedback.any?

      checks = fetch_check_runs(client, project, pr_data) if pr_data
      ci_failure_triggers_with_retry(checks, client:, project:, issue:) +
        changes_requested_from_reviews(project, reviews, last_completed_run(project, issue))
    end

    # Strict TDD receives its verdict through the human-applied label workflow.
    # Bind that observed label verdict to this scan's PR head so Inbox can
    # distinguish it from historical verdict evidence.
    # @spec INBOX-PROGRESS-002
    def record_strict_tdd_label_verdict_head!(project, issue, head_sha)
      return if issue.local_control_state? || head_sha.blank?
      return unless issue.effective_tdd_review_state.in?(%w[approved changes_requested])

      verdict_label = issue.effective_tdd_review_state == "approved" ? TDD_TESTS_APPROVED_LABEL : TDD_TEST_CHANGES_REQUESTED_LABEL
      return unless strict_tdd_verdict_applied_to_head?(project, issue, verdict_label, head_sha)

      issue.update!(tdd_review_head_sha: head_sha) unless issue.tdd_review_head_sha == head_sha
    end

    def strict_tdd_verdict_applied_to_head?(project, issue, verdict_label, head_sha)
      revision = latest_completed_tdd_test_revision_run(project, issue)
      applied_at = latest_label_applied_at(project, issue, verdict_label)

      revision&.result_commit_sha == head_sha && applied_at.present? && applied_at >= revision.completed_at
    end

    def scan_non_strict_tdd_draft_pr(project, client, issue, pr_data: nil) # @spec TDD-PR-006 TDD-PR-011
      all_reviews = fetch_reviews(client, project, issue)
      unresolved_threads = fetch_unresolved_threads(client, project, issue)
      return :skipped if all_reviews.nil? || unresolved_threads.nil?

      reviews = current_tdd_test_review_verdicts(project, issue, all_reviews, pr_data:)
      unresolved_threads = current_tdd_unresolved_threads(project, issue, unresolved_threads, reviews:, pr_data:)
      last_run = last_completed_run(project, issue)
      status_triggers = check_review_bot_status(reviews, unresolved_threads,
        project: project, last_run: last_run, client: client, issue: issue,
        allowed_bot_logins: tdd_paid_agent_review_logins)

      if status_triggers.any? { |trigger| trigger[:data_incomplete] }
        return draft_trigger_payload(issue, status_triggers)
      end

      rejected = tdd_review_rejected?(status_triggers)
      clean_review, clean_run = completed_tdd_test_contract_review(project, issue, reviews)
      approved_contract = owner_approved_tdd_test_contract_for(project, client, issue, pr_data, all_reviews,
        rejected:, clean_review:)

      if approved_contract
        return scan_owner_approved_tdd_contract(project, client, issue, pr_data:,
          approved_contract:, all_reviews:, reviews:, unresolved_threads:,
          rejected:, clean_review:, clean_run:)
      end

      if rejected
        return tdd_rejection_trigger(project, client, issue, tdd_mode: "non_strict", reviews:, unresolved_threads:, pr_data:)
      end

      if clean_review
        reconcile_verified_tdd_review_capability_stop(project, issue, review: clean_review, run: clean_run, pr_data:)
        sync_tdd_test_review_verdict!(client, project, issue, TDD_TESTS_APPROVED_LABEL,
          head_sha: pr_head_sha(pr_data))
        issue.update!(review_goal_retry_count: 0) if issue.review_goal_retry_count.positive?
        return tdd_followup_trigger(issue,
          type: "tdd_tests_approved",
          details: "Automated test review approved the proposed tests")
      end

      return if tdd_review_goal_retry_limit_reached?(project, issue)

      pending_review = tdd_contract_review_pending(project, issue)
      draft_trigger_payload(issue, pending_review) if pending_review.any?
    end

    # The owner-approval compare is two heavy GitHub reads, so only perform it
    # when the result can change the outcome: an existing capability stop to
    # reconcile, a reported rejection to classify, or a clean review to attribute.
    # @spec TDD-PR-011
    def owner_approved_tdd_test_contract_for(project, client, issue, pr_data, reviews, rejected:, clean_review:)
      return unless rejected || clean_review || tdd_review_capability_blocker?(issue)

      owner_approved_tdd_test_contract(project, client, pr_data, reviews)
    end

    def tdd_review_capability_blocker?(issue)
      PullRequests::TechnicalMergeBlockers.entries(issue).any? { |entry| entry["key"] == "tdd_review_capability" }
    end

    # Owner approval reconciles the obsolete capability stop and retains later
    # coverage findings, but per TDD-PR-011 it never grants another
    # implementation attempt: implementation still requires a clean purpose-bound
    # review, and a coverage-only finding holds the PR rather than queuing a run.
    # @spec TDD-PR-011
    def scan_owner_approved_tdd_contract(project, client, issue, pr_data:, approved_contract:, all_reviews:,
      reviews:, unresolved_threads:, rejected:, clean_review:, clean_run:)
      if rejected
        feedback = tdd_rejection_feedback(project, client, issue, reviews:, unresolved_threads:, pr_data:)
        classification = Tdd::ClassifyTestReviewFeedback.call(project:, feedback:) if feedback.present?
        unless classification&.outcome == "coverage_only"
          return tdd_rejection_trigger(project, client, issue,
            tdd_mode: "non_strict", feedback:, classification:, reviews:, unresolved_threads:, pr_data:)
        end
      end

      reconciled = reconcile_owner_approved_tdd_review_capability_stop(project, issue,
        approved_contract:, findings: feedback, pr_data:)
      reconcile_verified_tdd_review_capability_stop(project, issue, review: clean_review, run: clean_run, pr_data:) if clean_review

      if reconciled || clean_review
        independent = tdd_review_stop_independent_triggers(project, client, issue, pr_data:, reviews: all_reviews)
        return draft_trigger_payload(issue, independent) if independent.any?
      end

      if clean_review
        sync_tdd_test_review_verdict!(client, project, issue, TDD_TESTS_APPROVED_LABEL,
          head_sha: pr_head_sha(pr_data))
        issue.update!(review_goal_retry_count: 0) if issue.review_goal_retry_count.positive?
        return tdd_followup_trigger(issue,
          type: "tdd_tests_approved",
          details: "Automated test review approved the owner-approved proposed tests",
          owner_approved_test_contract: true,
          contract_identity: approved_contract.slice(:review_id, :approved_sha, :contract_paths))
      end

      return owner_approved_tdd_contract_hold(issue, approved_contract) if reconciled

      pending = tdd_contract_review_pending(project, issue)
      return draft_trigger_payload(issue, pending) if pending.any?

      :not_applicable
    end

    # The owner approved the frozen contract, so the obsolete capability stop is
    # reconciled, but TDD-PR-011 forbids granting another implementation attempt.
    # Hold the PR (a noop in the review strategy) with the retained finding
    # recorded in the blocker audit instead of queuing a create_pr follow-up.
    # @spec TDD-PR-011
    def owner_approved_tdd_contract_hold(issue, approved_contract)
      tdd_followup_trigger(issue,
        type: TDD_OWNER_APPROVED_CONTRACT_HELD_TRIGGER,
        details: "Trusted owner approved the unchanged test contract; recovery reconciled the capability stop " \
          "without granting another implementation attempt, and later coverage findings remain visible.",
        owner_approved_test_contract: true,
        contract_identity: approved_contract.slice(:review_id, :approved_sha, :contract_paths))
    end

    def tdd_contract_review_pending(project, issue)
      check_paid_agent_review_status(project, issue).map { |trigger| trigger.merge(tdd_review_purpose: "test_contract") }
    end

    # @spec TDD-PR-010
    def reconcile_verified_tdd_review_capability_stop(project, issue, review:, run:, pr_data:)
      head_sha = pr_head_sha(pr_data)
      return unless head_sha.to_s.match?(/\A[0-9a-f]{40}\z/)
      return unless review[:commit_id] == head_sha

      entry = PullRequests::TechnicalMergeBlockers.entries(issue)
        .find { |item| item["key"] == "tdd_review_capability" }
      return unless entry

      PullRequests::TechnicalMergeBlockers.resolve_observed!(issue:, actor: project.effective_owner,
        key: entry.fetch("key"), version: entry.fetch("version"), head_sha:,
        evidence: "Native clean test_contract review #{review[:id]} from run #{run.id} verified on the current PR head.")
    rescue ArgumentError => error
      logger.warn(message: "tdd_review.capability_stop_unchanged", project_id: project.id,
        issue_id: issue.id, error_class: error.class.name)
      nil
    end

    # An owner can freeze the red-phase contract at a review revision. A later
    # automated review may report coverage gaps, but it cannot replace that
    # decision while the exact tests and intent documents remain unchanged.
    # @spec TDD-PR-011
    def owner_approved_tdd_test_contract(project, client, pr_data, reviews)
      approval = Reviews::OwnerApproval.latest_approval(project:, reviews:)
      approved_sha = approval&.fetch(:commit_id, nil).to_s
      head_sha = pr_head_sha(pr_data).to_s
      base_sha = pr_base_sha(pr_data).to_s
      return unless [ approved_sha, head_sha, base_sha ].all? { |sha| sha.match?(/\A[0-9a-f]{40}\z/) }

      approved_comparison = client.detailed_compare_evidence(project.full_name, base_sha, approved_sha,
        max_files: OWNER_APPROVED_CONTRACT_COMPARE_MAX_FILES)
      merge_base_sha = approved_comparison.fetch(:merge_base_sha).to_s
      return unless merge_base_sha.match?(/\A[0-9a-f]{40}\z/)

      approved_files = approved_comparison.fetch(:files)
      contract_paths = approved_files.filter_map { |file| file[:filename] if tdd_contract_path?(file[:filename]) }
      unless contract_paths.any? { |path| PullRequests::ReviewSurface::TEST_FILE_PATTERN.match?(path) }
        log_owner_approved_contract_decline(project, "missing_tests")
        return
      end
      if project.lid_mode.present? && !contract_paths.any? { |path| tdd_intent_path?(path) }
        log_owner_approved_contract_decline(project, "missing_intent")
        return
      end
      comparison = client.detailed_compare_evidence(project.full_name, approved_sha, head_sha,
        max_files: OWNER_APPROVED_CONTRACT_COMPARE_MAX_FILES)
      unless comparison.fetch(:status).in?(%w[ahead identical])
        log_owner_approved_contract_decline(project, "not_ancestor", status: comparison.fetch(:status))
        return
      end

      changed_paths = comparison.fetch(:files).flat_map { |file| [ file[:filename], file[:previous_filename] ] }.compact_blank
      if changed_paths.any? { |path| tdd_contract_path?(path) }
        log_owner_approved_contract_decline(project, "changed", changed_paths: changed_paths.first(5))
        return
      end

      { review_id: approval[:id], approved_sha:, contract_paths: contract_paths.sort }
    rescue GithubClient::AuthenticationError
      raise
    rescue GithubClient::Error => error
      logger.warn(message: "tdd_review.owner_approved_contract_compare_failed", project_id: project.id,
        error_class: error.class.name)
      nil
    end

    def tdd_contract_path?(path)
      PullRequests::ReviewSurface::TEST_FILE_PATTERN.match?(path.to_s) ||
        tdd_intent_path?(path)
    end

    def tdd_intent_path?(path)
      PullRequests::ReviewSurface::LID_DOC_PATTERN.match?(path.to_s)
    end

    def log_owner_approved_contract_decline(project, reason, **metadata)
      logger.info(message: "tdd_review.owner_approved_contract_#{reason}", project_id: project.id, **metadata)
    end

    def reconcile_owner_approved_tdd_review_capability_stop(project, issue, approved_contract:, findings:, pr_data:)
      head_sha = pr_head_sha(pr_data)
      return false unless head_sha.to_s.match?(/\A[0-9a-f]{40}\z/)

      entry = PullRequests::TechnicalMergeBlockers.entries(issue)
        .find { |item| item["key"] == "tdd_review_capability" }
      return false unless entry

      PullRequests::TechnicalMergeBlockers.resolve_observed!(issue:, actor: project.effective_owner,
        key: entry.fetch("key"), version: entry.fetch("version"), head_sha:,
        evidence: owner_approved_contract_evidence(approved_contract, findings))
      true
    rescue ArgumentError => error
      logger.warn(message: "tdd_review.owner_approved_contract_stop_unchanged", project_id: project.id,
        issue_id: issue.id, error_class: error.class.name)
      false
    end

    # Records the owner approval, frozen contract identity, retained finding
    # provenance, and a bounded excerpt of the finding bodies so an operator can
    # see the later coverage findings in the persisted blocker audit (TDD-PR-011).
    def owner_approved_contract_evidence(approved_contract, findings)
      review_ids = Array(findings&.fetch("reviews", [])).map { |review| review.fetch("review_id") }
      evidence = "Trusted owner test-contract approval #{approved_contract.fetch(:review_id)} at " \
        "#{approved_contract.fetch(:approved_sha)} verified unchanged contract " \
        "#{bounded_list(approved_contract.fetch(:contract_paths), 400)} on current PR head; " \
        "later coverage review findings #{bounded_list(review_ids, 200)} remain visible."
      excerpt = owner_approved_finding_excerpt(findings)
      evidence = "#{evidence} Findings: #{excerpt}" if excerpt.present?
      evidence.truncate(1000)
    end

    def bounded_list(items, limit)
      listed = items.first(5).join(", ")
      listed = "#{listed} (+#{items.size - 5} more)" if items.size > 5
      listed.truncate(limit)
    end

    def owner_approved_finding_excerpt(findings)
      return if findings.blank?

      bodies = Array(findings["reviews"]).filter_map { |review| review["body"].presence }
      bodies += Array(findings["threads"]).flat_map do |thread|
        Array(thread["comments"]).filter_map { |comment| comment["body"].presence }
      end
      return if bodies.empty?

      bodies.join(" | ").squish.truncate(300)
    end

    def current_tdd_test_review_verdicts(project, issue, reviews, pr_data: nil)
      paid_agent_logins = tdd_paid_agent_review_logins

      reviews.select do |review|
        paid_agent_logins.include?(review[:user_login]&.downcase) &&
          tdd_review_current_for_revision?(project, issue, review, pr_data:)
      end
    end

    # GitHub does not resolve threads when their review is dismissed. Drop
    # paid-agent comments from an older revision, or comments superseded by a
    # tracked purpose-bound clean review. Preserve other reviewers' comments.
    # @spec TDD-PR-006 TDD-PR-008
    def current_tdd_unresolved_threads(project, issue, unresolved_threads, reviews:, pr_data: nil)
      paid_agent_logins = tdd_paid_agent_review_logins
      clean_review_at = completed_tdd_test_contract_review(project, issue, reviews)&.first&.fetch(:submitted_at)

      unresolved_threads.map do |thread|
        comments = thread[:comments].reject do |comment|
          comment_created_at = tdd_thread_comment_created_at(comment)
          paid_agent_logins.include?(comment[:author]&.downcase) &&
            (!tdd_thread_comment_current_for_revision?(project, issue, comment, pr_data:) ||
              clean_review_at && comment_created_at && comment_created_at < clean_review_at)
        end
        thread.merge(comments: comments)
      end
    end

    def tdd_thread_comment_created_at(comment)
      created_at = comment[:created_at]
      created_at.is_a?(String) ? Time.parse(created_at) : created_at
    end

    def completed_tdd_test_contract_review(project, issue, reviews, include_manual: false)
      latest = latest_allowed_bot_review(reviews, tdd_paid_agent_review_logins)
      return unless latest&.dig(:state).to_s.upcase.in?(%w[COMMENTED APPROVED])
      return unless review_bot_review_status_from(reviews, latest) == :clean

      run = tracked_tdd_test_contract_review_run(project, issue, latest[:id], include_manual:)
      [ latest, run ] if run&.external_metadata.to_h["tdd_review_purpose"] == AgentRun::TDD_TEST_REVIEW_PURPOSE
    end

    # GitHub rounds submitted_at to seconds, while posting paths record their
    # local completion time. The review URL contains GitHub's stable review ID;
    # callers retain GitHub's timestamp for ordering review-thread comments.
    # @spec TDD-PR-008
    def tracked_tdd_test_contract_review_run(project, issue, review_id, include_manual:)
      review_id = review_id.to_s
      return unless review_id.match?(/\A\d+\z/)

      runs = include_manual ? all_review_runs(project, issue) : attempted_automatic_review_runs(project, issue)
      runs.paid_native.completed
        .where("review_url LIKE ?", "%#pullrequestreview-#{review_id}")
        .order(review_posted_at: :desc)
        .first
    end

    def tdd_review_current_for_revision?(project, issue, review, pr_data: nil)
      tdd_revision_current?(project, issue, commit: review[:commit_id], timestamp: review[:submitted_at], pr_data:)
    end

    def tdd_thread_comment_current_for_revision?(project, issue, comment, pr_data: nil)
      tdd_revision_current?(project, issue, commit: comment[:commit_id], timestamp: comment[:created_at], pr_data:)
    end

    def tdd_revision_current?(project, issue, commit:, timestamp:, pr_data: nil)
      current_head_sha = pr_head_sha(pr_data)
      commit = commit.presence
      return commit == current_head_sha if commit && current_head_sha

      baseline = latest_completed_tdd_test_revision_run(project, issue)
      return false unless baseline&.completed_at && timestamp

      timestamp >= baseline.completed_at
    end

    # @spec TDD-PR-007
    def effective_tdd_review_state_for_current_revision(project, issue)
      state = issue.effective_tdd_review_state
      return state unless state.in?(%w[approved changes_requested])
      return state if issue.local_control_state?

      verdict_label = state == "approved" ? TDD_TESTS_APPROVED_LABEL : TDD_TEST_CHANGES_REQUESTED_LABEL
      return state if tdd_verdict_current_for_revision?(project, issue, verdict_label)

      "ready_for_review"
    end

    def tdd_verdict_current_for_revision?(project, issue, verdict_label)
      revision = latest_completed_tdd_test_revision_run(project, issue)
      return true unless revision&.completed_at

      applied_at = latest_label_applied_at(project, issue, verdict_label)
      return true unless applied_at

      applied_at >= revision.completed_at
    end

    def latest_completed_tdd_test_revision_run(project, issue)
      pr_run_history_scope(project, issue)
        .where(goal: "create_pr", tdd_phase: [ nil, "test_writing" ])
        .where.not(result_commit_sha: nil)
        .completed
        .order(completed_at: :desc)
        .first
    end

    # @spec TDD-PR-009
    def tdd_implementation_completed_for_current_revision?(project, issue)
      approved_at = tdd_tests_approved_at(project, issue)
      return false unless approved_at

      revision = latest_completed_tdd_test_revision_run(project, issue)
      approval = tdd_approval_snapshot(approved_at, revision)
      boundary = [ approved_at, revision&.completed_at ].compact.max
      pr_run_history_scope(project, issue)
        .where(goal: "create_pr", source_pull_request_number: issue.github_number, tdd_phase: %w[test_fixing refactor],
          tdd_returned_to_test_review: false)
        .completed
        .where.not(result_commit_sha: [ nil, "" ])
        .where("created_at > ?", boundary)
        .where("external_metadata -> 'tdd_approval' IS NULL OR external_metadata -> 'tdd_approval' = ?::jsonb",
          approval.to_json)
        .exists?
    end

    def tdd_approval_snapshot(approved_at, revision) # @spec TDD-PR-009
      { approved_at: approved_at.utc.iso8601(6),
        test_revision_sha: revision&.result_commit_sha }.compact
    end

    def tdd_tests_approved_at(project, issue)
      return issue.tdd_review_approved_at if issue.local_control_state?

      newest_label_applied_at(project, issue, TDD_TESTS_APPROVED_LABEL)
    end

    def newest_label_applied_at(project, issue, label)
      event = cached_label_evidence(project, issue, [ project.id, issue.github_number, label, :newest_event_page ]) do
        events = project.client.recent_issue_events(project.full_name, issue.github_number)
        latest_label_transition(events, label)
      end
      return event.created_at if event&.event == "labeled"
      return unless label == TDD_TESTS_APPROVED_LABEL

      repository_events = cached_label_evidence(project, issue, [ project.id, label, :repository_event_window ]) do
        project.client.recent_repository_label_events(project.full_name, label)
      end
      fallback = repository_events&.[](issue.github_number)
      return unless fallback&.event == "labeled"
      return if event && (label_transition_order(fallback) <=> label_transition_order(event)) != 1
      return if (historical = historical_label_applied_at(project, issue, label)) && historical > fallback.created_at

      fallback.created_at
    end

    def latest_label_transition(events, label)
      Array(events).select do |event|
        %w[labeled unlabeled].include?(event.event) && event.created_at &&
          Automation::LabelPolicy.event_label_name(event) == label
      end.max_by { |event| label_transition_order(event) }
    end

    def label_transition_order(event)
      [ event.created_at, event.respond_to?(:id) ? event.id.to_i : 0 ]
    end

    def latest_label_applied_at(project, issue, label)
      historical = historical_label_applied_at(project, issue, label)
      return historical unless label == TDD_TESTS_APPROVED_LABEL

      # Missing recent evidence cannot erase a known verdict; a newer approval
      # must also supersede an older verdict found in the history window.
      [ historical, newest_label_applied_at(project, issue, label) ].compact.max
    end

    def historical_label_applied_at(project, issue, label)
      cached_label_evidence(project, issue, [ project.id, issue.github_number, label, :history_window ]) do
        Array(Automation::LabelPolicy.label_events_for(project, issue))
          .select { |event| event.event == "labeled" && Automation::LabelPolicy.event_label_name(event) == label }
          .filter_map(&:created_at)
          .max
      end
    end

    def cached_label_evidence(project, issue, cache_key)
      return @label_applied_at_cache[cache_key] if @label_applied_at_cache.key?(cache_key)

      @label_applied_at_cache[cache_key] = yield
    rescue GithubClient::RateLimitError
      raise
    rescue => e
      logger.warn(
        message: "github_sync.issue_events_fetch_failed",
        project_id: project.id,
        issue_id: issue.id,
        github_number: issue.github_number,
        error_class: e.class.name,
        error: e.message
      )
      @label_applied_at_cache[cache_key] = nil
    end

    def tdd_test_review_pr?(issue)
      return issue.tdd_review_state.present? if issue.local_control_state?

      tdd_review_labels(issue).any?
    end

    def tdd_review_labels(issue)
      issue.labels & [
        TDD_TESTS_READY_FOR_REVIEW_LABEL,
        TDD_TESTS_APPROVED_LABEL,
        TDD_TEST_CHANGES_REQUESTED_LABEL
      ]
    end

    def tdd_review_rejected?(triggers)
      Array(triggers).any? do |trigger|
        %w[review_bot_comments review_bot_threads].include?(trigger[:type].to_s)
      end
    end

    # @spec TDD-PR-007 TDD-PR-008
    def tdd_rejection_trigger(project, client, issue, tdd_mode:, feedback: nil, classification: :not_classified,
      reviews: nil, unresolved_threads: nil, pr_data: nil)
      return tdd_draft_review_limit_result(project, client, issue) if draft_review_limit_reached?(project, issue)

      feedback ||= tdd_rejection_feedback(project, client, issue, reviews:, unresolved_threads:, pr_data:)
      return escalate_trigger(issue, reason: "TDD test review requested changes, but no trusted current feedback is accessible") if feedback.blank?

      if tdd_mode == "non_strict"
        classification = Tdd::ClassifyTestReviewFeedback.call(project:, feedback:) if classification == :not_classified
        return tdd_feedback_classification_unavailable(project, issue, pr_data:) unless classification
        return recover_unverified_tdd_review(project, issue, pr_data:,
          reason: "Missing-implementation feedback cannot verify the red-phase test contract.") if classification.outcome == "missing_implementation"
        return recover_unverified_tdd_review(project, issue, pr_data:,
          reason: "The red-phase test-contract review capability is unavailable.") if classification.outcome == "capability_unavailable"

        unless classification.outcome == "coverage_only"
          feedback = classification.feedback
          return tdd_feedback_classification_unavailable(project, issue, pr_data:) if feedback.blank?
        end
      end

      if repeated_tdd_no_changes?(project, issue, feedback)
        return escalate_trigger(issue, reason: "TDD test revision reported no changes for the same unresolved feedback")
      end

      sync_tdd_test_review_verdict!(client, project, issue, TDD_TEST_CHANGES_REQUESTED_LABEL,
        head_sha: pr_head_sha(pr_data))
      tdd_followup_trigger(issue,
        type: "tdd_test_changes_requested",
        details: "Test review requested changes before implementation",
        feedback: feedback)
    end

    def recover_unverified_tdd_review(project, issue, pr_data:, reason:)
      if issue.review_goal_retry_count.to_i >= review_goal_max_retries(project)
        stop_details = record_tdd_review_technical_stop(project, issue, pr_data:, reason:)
        return tdd_followup_trigger(issue, type: "tdd_review_technical_stop",
          details: stop_details || "Test-contract review remained unverified after bounded recovery")
      end

      draft_trigger_payload(issue, [ {
        type: "review_goal_retry",
        details: "Retrying unverified test-contract review",
        tdd_review_purpose: "test_contract"
      } ]).merge(current_review_goal_retry_count: issue.review_goal_retry_count)
    end

    def record_tdd_review_technical_stop(project, issue, pr_data:, reason:)
      head_sha = pr_head_sha(pr_data)
      return unless head_sha.to_s.match?(/\A[0-9a-f]{40}\z/)

      existing = PullRequests::TechnicalMergeBlockers.entries(issue)
        .find { |entry| entry["key"] == "tdd_review_capability" && entry["head_sha"] == head_sha }
      return if existing

      owner_issue = issue.parent_issue
      unless owner_issue && owner_issue.project_id == issue.project_id && !owner_issue.is_pull_request?
        return "Link a source issue in this project before recording the test-review technical stop."
      end

      PullRequests::TechnicalMergeBlockers.record!(issue:, actor: project.effective_owner,
        key: "tdd_review_capability", head_sha:,
        reason:,
        owner_issue_id: owner_issue.id,
        release_condition: "Verify a purpose-bound test-contract review on this PR head.")
      nil
    end

    def tdd_feedback_classification_unavailable(project, issue, pr_data:)
      stop_details = record_tdd_review_technical_stop(project, issue, pr_data:,
        reason: "Trusted red-phase review feedback could not be classified safely.")
      tdd_followup_trigger(issue, type: "tdd_review_technical_stop",
        details: stop_details || "Trusted test-review feedback could not be classified safely")
    end

    # A rejected test verdict is an automatic draft follow-up just like CI or
    # review-bot feedback. Let real human threads fall through to the normal
    # draft scan, but never let a persistent TDD verdict bypass the hard cap.
    def tdd_draft_review_limit_result(project, client, issue)
      unresolved_threads = fetch_unresolved_threads(client, project, issue)
      return :skipped if unresolved_threads.nil?
      return :not_applicable if human_review_thread_triggers(project, unresolved_threads).any?

      escalate_trigger(issue)
    end

    def tdd_rejection_feedback(project, client, issue, reviews: nil, unresolved_threads: nil, pr_data: nil)
      reviews ||= fetch_reviews(client, project, issue)
      unresolved_threads ||= fetch_unresolved_threads(client, project, issue)
      return if reviews.nil? || unresolved_threads.nil?

      reviews = reviews.select { |review| tdd_review_current_for_revision?(project, issue, review, pr_data:) }
      review_feedback = reviews.filter_map do |review|
        next unless trusted_tdd_feedback_author?(project, review[:user_login])
        next if review[:body].blank?

        { "review_id" => review[:id], "author" => review[:user_login], "body" => review[:body], "submitted_at" => review[:submitted_at] }
      end
      thread_feedback = unresolved_threads.filter_map do |thread|
        comments = thread[:comments].filter_map do |comment|
          next unless trusted_tdd_feedback_author?(project, comment[:author])
          next unless tdd_thread_comment_current_for_revision?(project, issue, comment, pr_data:)
          next if comment[:body].blank?

          { "author" => comment[:author], "body" => comment[:body], "path" => comment[:path], "line" => comment[:line] }
        end
        next if comments.empty?

        { "thread_id" => thread[:id], "comments" => comments }
      end
      return if review_feedback.empty? && thread_feedback.empty?

      payload = { "reviews" => review_feedback, "threads" => thread_feedback }
      payload["fingerprint"] = Digest::SHA256.hexdigest(tdd_feedback_fingerprint_payload(payload).to_json)
      payload
    end

    def tdd_feedback_fingerprint_payload(payload)
      payload.merge("reviews" => payload.fetch("reviews").map { |review| review.except("submitted_at") })
    end

    def trusted_tdd_feedback_author?(project, login)
      PromptAssembly::Trust.human_trusted?(project, login) || tdd_paid_agent_review_logins.include?(login.to_s.downcase)
    end

    def repeated_tdd_no_changes?(project, issue, feedback)
      run = pr_run_history_scope(project, issue)
        .where(goal: "create_pr", tdd_phase: "test_writing", status: "no_output", error_message: "no_changes")
        .order(completed_at: :desc)
        .first
      run&.external_metadata&.dig("tdd_review_feedback", "fingerprint") == feedback["fingerprint"]
    end

    def tdd_followup_trigger(issue, type:, details:, feedback: nil, **metadata)
      approval = if type == "tdd_tests_approved"
        approved_at = tdd_tests_approved_at(issue.project, issue)
        revision = latest_completed_tdd_test_revision_run(issue.project, issue)
        tdd_approval_snapshot(approved_at, revision) if approved_at
      end
      trigger = { type: type, details: details, feedback: feedback }.compact.merge(metadata)
      trigger[:evidence] = { tdd_approval: approval } if approval
      log_triggers(issue.project, issue, [ trigger ])

      {
        focus: feedback ? "tdd_test_revision" : "general",
        issue_id: issue.id,
        pr_number: issue.github_number,
        triggers: [ trigger ],
        phase: issue.pr_review_phase,
        labels_to_remove: [],
        current_draft_review_count: issue.draft_review_count
      }
    end

    def sync_tdd_test_review_verdict!(client, project, issue, verdict_label, head_sha:)
      if issue.local_control_state?
        return issue.approve_tdd_tests!(head_sha:) if verdict_label == TDD_TESTS_APPROVED_LABEL

        return issue.request_tdd_test_changes!(head_sha:)
      end

      labels_to_remove = [
        TDD_TESTS_READY_FOR_REVIEW_LABEL,
        TDD_TESTS_APPROVED_LABEL,
        TDD_TEST_CHANGES_REQUESTED_LABEL
      ] - [ verdict_label ]

      labels_to_remove.each do |label|
        client.remove_label_from_issue(project.full_name, issue.github_number, label) if issue.has_label?(label)
      end
      client.add_labels_to_issue(project.full_name, issue.github_number, [ verdict_label ]) unless issue.has_label?(verdict_label)

      issue.update!(labels: (issue.labels - labels_to_remove + [ verdict_label ]).uniq, tdd_review_head_sha: head_sha)
    end

    # Returns the paid_agent_review_pending trigger when present, or nil.
    # Used as a hard gate to suppress create_pr-eligible triggers in the
    # same cycle, since both runs would share /workspace.
    def pending_review_trigger(triggers)
      Array(triggers).find { |t| t[:type] == "paid_agent_review_pending" }
    end

    def pass_through_triggers(triggers)
      Array(triggers).select { |t| PASS_THROUGH_TRIGGER_TYPES.include?(t[:type].to_s) }
    end

    # Emit a structured log when the gate suppresses other actionable
    # triggers so operators can see why a CI failure or thread comment
    # didn't translate into a create_pr follow-up this cycle.
    def log_review_pending_gate(project, issue, suppressed:)
      return if suppressed.empty?

      logger.info(
        message: "pr_scanner.review_pending_gate",
        project_id: project.id,
        issue_id: issue&.id,
        pr_number: issue&.github_number,
        suppressed_trigger_types: Array(suppressed).map { |t| t[:type] }.uniq
      )
    end

    # Bot-authored PRs (Dependabot, Renovate) skip review requirements.
    # CI failures and merge conflicts trigger auto-continue; green CI advances
    # to ready.
    def scan_bot_authored_draft_pr(project, client, issue, pr_data: nil)
      pr_data ||= fetch_pr_data(client, project, issue)
      return :skipped if pr_data.nil?

      checks = fetch_check_runs(client, project, pr_data)
      ci_triggers = ci_failure_triggers(checks || [])
      conflict_triggers = check_merge_conflicts(project, issue, pr_data)
      triggers = ci_triggers + conflict_triggers

      if triggers.any?
        log_triggers(project, issue, triggers)
        return draft_trigger_payload(issue, triggers)
      end

      if !checks.nil? && checks.any? && all_checks_green?(checks)
        return ready_for_owner_trigger(issue)
      end

      nil
    end

    # --- Ready phase scanning ---

    # @spec TEMPORAL-ORCHESTRATION-036
    def scan_ready_pr(project, client, issue, pr_data:)
      return :skipped if pr_data.nil?

      checks = fetch_check_runs(client, project, pr_data)
      mergeable = pr_data && pr_data[:mergeable]
      progress_state = pr_progress_state(project, issue)

      if third_party_bot_author?(project, issue.github_creator_login)
        return scan_bot_authored_ready_pr(
          project,
          client,
          issue,
          pr_data: pr_data,
          checks: checks,
          mergeable: mergeable,
          progress_state: progress_state
        )
      end

      reviews = fetch_reviews(client, project, issue)
      unresolved_threads = fetch_unresolved_threads(client, project, issue)
      automatic_merge_active = auto_merge_active?(project, issue)

      auto_merge_evaluation = analyze_auto_merge(project, client, issue,
        pr_data: pr_data,
        checks: checks,
        reviews: reviews,
        unresolved_threads: unresolved_threads,
        progress_state: progress_state)

      if automatic_merge_active && auto_merge_evaluation&.analysis&.eligible?
        track_approval_wait!(project, issue, blocked_only_on_approval: false)
        return owner_approved_trigger(issue)
      end

      signals = auto_merge_evaluation&.signals

      triggers = detect_ready_triggers(project, client, issue,
        pr_data: pr_data, checks: checks, reviews: reviews, unresolved_threads: unresolved_threads)
      return :skipped if triggers.nil?

      if triggers.empty?
        stale_owner_review_trigger = if automatic_merge_active
          owner_approval_stale_trigger(project, issue, pr_data, client:, reviews:)
        end
        unless stale_owner_review_trigger.nil?
          track_approval_wait!(project, issue, blocked_only_on_approval: false)
          return stale_owner_review_trigger
        end

        # No actionable signal and not auto-merge eligible. When the *only*
        # thing between this PR and a merge is the owner's approval, that
        # wait is tracked and — past the project ceiling — escalated.
        blocked_only_on_approval = automatic_merge_active &&
          blocked_only_on_approval?(project, client, issue, signals)
        track_approval_wait!(project, issue, blocked_only_on_approval: blocked_only_on_approval)

        if blocked_only_on_approval && approval_wait_exceeds_ceiling?(project, issue) # @spec PR-ESCALATION-024
          return approval_wait_escalate_trigger(project, issue)
        end

        return nil
      end

      track_approval_wait!(project, issue, blocked_only_on_approval: false)

      # Hard gate: stop queuing create_pr follow-ups once the total run limit
      # is hit and escalate instead (#3271).
      if total_followup_limit_reached?(project, issue)
        return :skipped if parked_review_feedback?(project, client, issue, pr_data, triggers)

        return followup_limit_escalate(issue, project)
      end

      log_triggers(project, issue, triggers)

      {
        focus: focus_for(issue.project, triggers),
        issue_id: issue.id,
        pr_number: issue.github_number,
        triggers: triggers,
        phase: "ready",
        labels_to_remove: extract_actionable_labels(triggers),
        current_followup_count: issue.pr_followup_count
      }
    end

    # Bot-authored PRs (Dependabot, Renovate) skip review requirements.
    # Auto-merge is handled by EvaluateDependabotAutoMergeActivity + DependabotAutoMergeJob.
    # This method persists auto-merge diagnostics for the bot path and detects
    # follow-up triggers (CI failures, merge conflicts, labels).
    def scan_bot_authored_ready_pr(project, client, issue, pr_data:, checks:, mergeable:, progress_state:)
      auto_merge_eligible_bot?(project, client, issue, checks:, mergeable:,
        head_sha: pr_head_sha(pr_data), integration_base_sha: pr_base_sha(pr_data))
      triggers = cheap_ready_triggers(project, issue, pr_data: pr_data, checks: checks)
      if triggers.empty?
        trigger = technical_followup_trigger(issue, pr_data:, checks:)
        triggers << trigger if trigger
      end

      return nil if triggers.empty?

      log_triggers(project, issue, triggers)

      {
        focus: focus_for(project, triggers),
        issue_id: issue.id,
        pr_number: issue.github_number,
        triggers: triggers,
        phase: "ready",
        labels_to_remove: extract_actionable_labels(triggers),
        current_followup_count: issue.pr_followup_count
      }
    end

    # Triggers detectable without additional GitHub API calls when checks
    # and pr_data are already in hand. Used as a cheap pre-gate before
    # the more expensive review-thread / comment-fetch path.
    def cheap_ready_triggers(project, issue, pr_data:, checks:)
      ci_failure_triggers(checks || []) +
        check_merge_conflicts(project, issue, pr_data) +
        check_actionable_labels(project, issue)
    end

    # @spec FOCUSED-RUN-014
    def parked_review_feedback?(project, client, issue, pr_data, triggers)
      defer_unchanged_review_feedback(project, client, issue, pr_data, { triggers: triggers }) == :skipped
    end

    # Hard gate based on the *total* number of create_pr follow-ups queued
    # for this PR (pr_followup_count), independent of the failure streak.
    # The streak can be falsely reset by completed create_pr runs that don't
    # resolve the triggering condition (e.g. a CI-fix run that pushes a commit
    # but leaves CI red). This gate provides a hard backstop that bounds the
    # loop regardless (#3271).
    # @spec PR-ESCALATION-028
    def total_followup_limit_reached?(project, issue)
      return false if project.pr_escalation_limits_suspended?

      return false unless issue.pr_review_phase.in?(%w[ready escalated])
      limit = project.max_pr_followup_runs
      return false if limit <= 0

      issue.pr_followup_count >= limit
    end

    def followup_limit_escalate(issue, project)
      escalate_trigger(issue,
        reason: followup_limit_reason(project, issue),
        reason_key: Issue::PR_ESCALATION_REASON_FAILURE_STREAK)
    end

    def followup_limit_reason(project, issue)
      "Follow-up run limit reached " \
        "(#{issue.pr_followup_count}/#{project.max_pr_followup_runs}); " \
        "triggering condition remains unresolved"
    end

    # --- Approval-wait escalation (awaiting_approval) ---

    # True when every automatic-merge precondition except owner approval is
    # satisfied: the PR is green, mergeable, free of outstanding review
    # feedback, conforms to its approved design, and held only by the human
    # approval gate. This is the "green and parked" state that has no trigger
    # of its own — nothing about it warrants agent work, which is exactly why
    # it can wait forever. A failed intent-conformance signal is a non-approval
    # blocker: pinging the owner for an approval that cannot clear the merge
    # would be misleading (RDR-067 Decision section).
    # @spec PR-ESCALATION-025 @spec INTENT-CONFORMANCE-009 @spec AUTO-MERGE-009
    def blocked_only_on_approval?(project, client, issue, signals)
      return false if project.owner_reviewer_login.blank?
      return false if signals.nil?
      return false if signals.owner_approved?
      return false unless signals.intent_conformance_ok?
      return false unless signals.checks_green?
      return false unless signals.mergeable?
      return false unless signals.review_feedback_clear?
      return false unless signals.blocking_reviews_complete?
      return false unless signals.reviews_fresh?
      return false if signals.skip_auto_merge?
      return false if signals.hold_for_review?

      # Signals resolve dependencies only when every other precondition
      # passed (they gate an extra API round-trip), so compute them here for
      # the blocked-only case: an unmerged dependency PR is a non-approval
      # blocker.
      dependencies_resolved?(client, project, issue)
    end

    # Stamps the approval wait on the first scan that observes the PR blocked
    # only on approval, and clears it whenever that stops being true. The
    # wait is measured from this observation — not PR creation — so a PR that
    # was legitimately in review for a week has not been waiting on approval
    # for a week, and any non-approval blocker resets the clock because the
    # wait is a property of the approval gate, not of the PR.
    # @spec PR-ESCALATION-025
    def track_approval_wait!(project, issue, blocked_only_on_approval:)
      if blocked_only_on_approval
        return if issue.awaiting_approval_since.present?

        issue.update_columns(awaiting_approval_since: Time.current)
        logger.info(
          message: "pr_scanner.approval_wait_started",
          project_id: project.id,
          pr_number: issue.github_number
        )
      elsif issue.awaiting_approval_since.present?
        issue.update_columns(awaiting_approval_since: nil)
        logger.info(
          message: "pr_scanner.approval_wait_cleared",
          project_id: project.id,
          pr_number: issue.github_number
        )
      end
    end

    # True once the PR has been blocked only on approval longer than the
    # project's ceiling. A ceiling of 0 (or less) disables the escalation:
    # the inbox entry and the review re-request stay the only nudges.
    # @spec PR-ESCALATION-024
    def approval_wait_exceeds_ceiling?(project, issue)
      ceiling_hours = project.pr_approval_escalation_hours.to_i
      return false if ceiling_hours <= 0
      return false if issue.awaiting_approval_since.blank?

      issue.awaiting_approval_since <= ceiling_hours.hours.ago
    end

    # The backstop escalation: past the ceiling, "nobody is coming" is a
    # genuine failure. Escalation fires exactly once per wait — once the
    # phase is escalated, recovery-only scanning takes over until the owner
    # approves (which merges the PR) or otherwise clears the hold.
    # @spec PR-ESCALATION-024
    def approval_wait_escalate_trigger(project, issue)
      escalate_trigger(issue,
        reason: "This PR has been green and waiting only for owner approval " \
                "for more than #{project.pr_approval_escalation_hours} hours",
        reason_key: Issue::PR_ESCALATION_REASON_AWAITING_APPROVAL)
    end

    # --- Escalated phase scanning ---

    # Recovery detection only. An escalated PR is the owner's problem until
    # they clear the escalation, so no CI, review-thread, merge-conflict, or
    # conversation triggers are collected and no follow-up run is queued.
    # Dismissal and draft-restart detection run ahead of this method in
    # scan_pr. Owner approval is checked here because it is an owner action
    # clearing the way to merge, not automation continuing on its own.
    # @spec PR-ESCALATION-001 @spec PR-ESCALATION-033
    def scan_escalated_pr(project, client, issue, pr_data: nil)
      return nil unless project.auto_merge_enabled?

      pr_data ||= fetch_pr_data(client, project, issue)
      return nil if pr_data.blank?
      return nil if pr_data.draft == true

      return owner_approved_trigger(issue) if owner_approval_clears_merge?(project, client, issue, pr_data)

      nil
    end

    def owner_approval_clears_merge?(project, client, issue, pr_data)
      checks = fetch_check_runs(client, project, pr_data)

      if third_party_bot_author?(project, issue.github_creator_login)
        return auto_merge_eligible_bot?(project, client, issue,
          checks: checks, mergeable: pr_data[:mergeable],
          head_sha: pr_head_sha(pr_data), integration_base_sha: pr_base_sha(pr_data))
      end

      auto_merge_eligible?(project, client, issue,
        pr_data: pr_data,
        checks: checks,
        reviews: fetch_reviews(client, project, issue),
        unresolved_threads: fetch_unresolved_threads(client, project, issue),
        progress_state: pr_progress_state(project, issue))
    end

    # --- Special trigger builders ---

    def ready_for_owner_trigger(issue, sidecar_triggers: [])
      triggers = [ { type: "ready_for_owner", details: "CI green, review bots clean" } ] + sidecar_triggers
      log_triggers(issue.project, issue, triggers)

      {
        focus: focus_for(issue.project, triggers),
        issue_id: issue.id,
        pr_number: issue.github_number,
        triggers: triggers,
        phase: issue.pr_review_phase,
        owner_reviewer_login: issue.project.owner_reviewer_login
      }
    end

    def escalate_trigger(issue, reason: "Draft review limit reached", reason_key: Issue::PR_ESCALATION_REASON_FAILURE_STREAK)
      log_triggers(issue.project, issue, [ { type: "escalate_to_owner" } ])

      {
        focus: focus_for(issue.project, [ { type: "escalate_to_owner", details: reason } ]),
        issue_id: issue.id,
        pr_number: issue.github_number,
        triggers: [ { type: "escalate_to_owner", details: reason, reason_key: reason_key } ],
        phase: issue.pr_review_phase,
        current_draft_review_count: issue.draft_review_count,
        owner_reviewer_login: issue.project.owner_reviewer_login
      }
    end

    # @spec PR-ESCALATION-008 @spec PR-ESCALATION-009
    def dismiss_escalation_trigger(issue, draft:, details:, owner_initiated: true, recovery_evidence: nil)
      log_triggers(issue.project, issue, [ { type: "dismiss_escalation" } ])

      trigger = {
        type: "dismiss_escalation",
        details: details,
        owner_initiated: owner_initiated,
        escalation_reason: issue.pr_escalation_reason,
        recovery_evidence: recovery_evidence
      }.compact

      {
        focus: focus_for(issue.project, [ trigger ]),
        issue_id: issue.id,
        pr_number: issue.github_number,
        triggers: [ trigger ],
        phase: "escalated",
        draft: draft == true,
        owner_reviewer_login: issue.project.owner_reviewer_login
      }
    end

    def owner_approved_trigger(issue)
      log_triggers(issue.project, issue, [ { type: "owner_approved" } ])

      {
        focus: focus_for(issue.project, [ { type: "owner_approved", details: "Owner approval requirement satisfied" } ]),
        issue_id: issue.id,
        pr_number: issue.github_number,
        triggers: [ { type: "owner_approved", details: "Owner approval requirement satisfied" } ],
        phase: "ready"
      }
    end

    # A PR that is otherwise fully green (no CI, thread, or review-bot
    # triggers) but blocked from auto-merge solely by a stale owner approval
    # gets nothing on GitHub: the original approval is still recorded there,
    # so the PR never surfaces in the owner's "Awaiting your review" queue.
    # Re-requesting review puts it back where the owner already looks.
    # Guarded to at most one request per HEAD sha via
    # `issue.owner_review_requested_sha`, stamped once the request is issued
    # (see GitHubPollWorkflow#record_owner_review_request).
    # @spec AUTO-MERGE-007
    def owner_approval_stale_trigger(project, issue, pr_data, client:, reviews:)
      return nil unless stale_approval_only_blocker?(issue)
      return nil unless owner_approval_stale_for_head?(project, issue, pr_data, client, reviews)

      head_sha = pr_data&.head&.sha
      return nil if head_sha.blank? || head_sha == issue.owner_review_requested_sha

      owner_reviewer_login = project.owner_reviewer_login
      return nil if owner_reviewer_login.blank?
      # GitHub rejects review requests for the PR author with a handled 422;
      # skip here so an owner-authored PR does not retry the same no-op forever.
      return nil if owner_is_pr_author?(project, pr_data)

      trigger = {
        type: "owner_approval_stale",
        details: "Owner approval is stale for the current HEAD commit; re-requesting review",
        head_sha: head_sha
      }
      log_triggers(project, issue, [ trigger ])

      {
        focus: focus_for(project, [ trigger ]),
        issue_id: issue.id,
        pr_number: issue.github_number,
        triggers: [ trigger ],
        phase: "ready",
        owner_reviewer_login: owner_reviewer_login
      }
    end

    # True when the only failed auto-merge blocker for this scan is the
    # review-freshness signal, i.e. every other auto-merge precondition
    # (CI, mergeability, review feedback, blocking reviews) is satisfied.
    # Also requires that no blocker was left `not_evaluated` (e.g. a
    # compare/merge-base API failure) — those signals are unproven, not
    # green, so we must not treat the PR as otherwise clean.
    # Reads the snapshot `auto_merge_eligible?` already staged earlier in
    # this same `scan_ready_pr` call.
    def stale_approval_only_blocker?(issue)
      snapshot = auto_merge_snapshots[issue.id]
      return false if snapshot.blank?

      failed = snapshot["failed"]
      not_evaluated = snapshot["not_evaluated"]
      return false if failed.blank?

      not_evaluated.blank? && failed.size == 1 && failed.first["signal"] == "reviews_fresh"
    end

    def draft_trigger_payload(issue, triggers)
      {
        focus: focus_for(issue.project, triggers),
        issue_id: issue.id,
        pr_number: issue.github_number,
        triggers: triggers,
        phase: issue.pr_review_phase,
        labels_to_remove: [],
        current_draft_review_count: issue.draft_review_count
      }
    end

    # --- Shared detection logic ---

    # Returns an array of trigger hashes, or nil when critical API
    # fetches failed *and* no actionable triggers were found — callers
    # use nil to avoid stamping last_pr_scan_at on an incomplete scan.
    #
    # Partial API failures no longer suppress the entire result: triggers
    # that can be evaluated without the failed endpoint (CI failures,
    # actionable labels, merge conflicts, etc.) are still returned. Only
    # when no triggers are found despite missing signal sources do we
    # return nil to prevent a false "all clear".
    # @spec TEMPORAL-ORCHESTRATION-036
    def detect_ready_triggers(project, client, issue, pr_data: UNFETCHED_READY_SIGNAL, checks: UNFETCHED_READY_SIGNAL,
      reviews: UNFETCHED_READY_SIGNAL, unresolved_threads: UNFETCHED_READY_SIGNAL)
      last_run = last_completed_run(project, issue)
      pr_data = fetch_pr_data(client, project, issue) if pr_data.equal?(UNFETCHED_READY_SIGNAL)
      checks = fetch_check_runs(client, project, pr_data) if checks.equal?(UNFETCHED_READY_SIGNAL)
      reviews = fetch_reviews(client, project, issue) if reviews.equal?(UNFETCHED_READY_SIGNAL)
      unresolved_threads = fetch_unresolved_threads(client, project, issue) if unresolved_threads.equal?(UNFETCHED_READY_SIGNAL)

      partial_failure = pr_data.nil? || checks.nil? || reviews.nil? || unresolved_threads.nil?

      triggers = []

      triggers.concat(ci_failure_triggers_with_retry(checks || [], client: client, project: project, issue: issue))
      triggers.concat(check_review_bot_status(reviews, unresolved_threads,
        project: project, last_run: last_run, client: client, issue: issue))
      triggers.concat(check_non_enabled_bot_reviews(reviews, unresolved_threads,
        project: project, last_run: last_run, client: client, issue: issue))
      triggers.concat(human_review_thread_triggers(project, unresolved_threads))
      triggers.concat(check_conversation_comments(client, project, issue, last_run, pr_data:))
      triggers.concat(standalone_review_feedback_from_reviews(project, reviews, last_run, issue: issue, client: client))
      triggers.concat(changes_requested_from_reviews(project, reviews, last_run))
      triggers.concat(check_actionable_labels(project, issue))
      triggers.concat(check_merge_conflicts(project, issue, pr_data))
      triggers.concat(page_load_regression_triggers(project, issue))
      triggers.concat(non_bot_review_gate_triggers(project, issue, pr_data, reviews, checks))

      # When a critical signal source failed but we found actionable
      # triggers from other sources, return them so downstream actions
      # are not suppressed. When no triggers were found and some sources
      # were unavailable, return nil to prevent stamping last_pr_scan_at
      # on a potentially incomplete "all clear".
      return nil if triggers.empty? && partial_failure

      if triggers.empty?
        trigger = technical_followup_trigger(issue, pr_data:, checks:)
        triggers << trigger if trigger
      end

      # Hard gate: a pending paid_agent review takes precedence over any
      # other actionable trigger for the PR — see scan_draft_pr for rationale.
      # merge_conflicts is the documented exception (#2324): code with
      # conflicts can't be meaningfully reviewed, so we let create_pr
      # address the conflict first.
      review_pending = pending_review_trigger(triggers)
      if review_pending
        passthrough = pass_through_triggers(triggers)
        log_review_pending_gate(project, issue, suppressed: triggers - [ review_pending ] - passthrough)
        return [ review_pending ] + passthrough
      end

      triggers
    end

    # @spec AUTO-MERGE-012
    def technical_followup_trigger(issue, pr_data:, checks:)
      evidence = PullRequests::TechnicalMergeBlockers.followup_evidence(issue:, head_sha: pr_data.head.sha, checks:)
      { type: "technical_merge_blocker", evidence: { technical_merge_blocker_followup: evidence } } if evidence
    end

    # A confirmed page load regression on a page this pull request touched
    # becomes a trigger like any other PR problem, so it inherits focus
    # resolution, per-PR suppression, and quality-gate admission. This activity
    # decides only whether a finding warrants a trigger; the focus it maps to
    # and its priority are owned by the focused-run vocabulary.
    # @spec PAGE-LOAD-FOLLOWUP-001, PAGE-LOAD-FOLLOWUP-002, PAGE-LOAD-FOLLOWUP-003,
    # PAGE-LOAD-FOLLOWUP-006
    def page_load_regression_triggers(project, issue)
      pr_number = issue.github_number
      return [] if pr_number.blank?
      return [] unless PageLoadPerformance::Settings.for(project).followup_enabled?
      return [] if active_page_load_run?(project, pr_number)

      # Signals#trigger keeps only the first matching trigger, so the order
      # here decides which route a follow-up run targets when a pull request
      # has several actionable findings: worst regression first, deterministically.
      findings = PageLoadRegressionFinding
        .where(project_id: project.id, pull_request_number: pr_number)
        .open_findings
        .actionable
        .followup_eligible
        .order(delta_ms: :desc, updated_at: :desc, id: :desc)

      findings.map do |finding|
        {
          type: "page_load_regression",
          details: "#{finding.route_name} slowed from #{finding.baseline_ms}ms to #{finding.current_ms}ms " \
                   "(#{finding.comparison_metric})",
          evidence: finding.evidence
        }
      end
    end

    # @spec PAGE-LOAD-FOLLOWUP-005
    def active_page_load_run?(project, pr_number)
      AgentRun
        .where(project_id: project.id, source_pull_request_number: pr_number, focus: "performance_regression")
        .where(status: AgentRun::AUTO_PICK_BLOCKING_STATUSES)
        .exists?
    end

    def resolve_focus(triggers) # @spec FOCUSED-RUN-002
      candidate_focuses = Array(triggers)
        .filter_map { |trigger| TRIGGER_TO_FOCUS[trigger[:type].to_s] }
        .uniq

      FOCUS_PRIORITY.find { |focus| candidate_focuses.include?(focus) } || "general"
    end

    def focus_for(_project, triggers)
      resolve_focus(triggers)
    end

    # Detect an authorized conversion to draft. An escalated PR needs evidence
    # of a trusted conversion event in this cycle and at this cycle's revision;
    # its current draft boolean is not itself an authority grant.
    # @spec PR-ESCALATION-005 @spec PR-ESCALATION-033
    def maybe_restart_draft(project, issue, pr_data)
      return false unless pr_data&.draft
      return false unless issue.pr_review_phase.in?(%w[ready escalated])

      expected_identity = draft_restart_identity(issue)
      boundary, cycle_head = draft_restart_boundary(issue)
      return false if boundary.blank? || cycle_head.blank? || pr_head_sha(pr_data) != cycle_head

      events = draft_transition_events(project, issue)
      return false unless authorized_draft_restart?(project, issue, pr_data, events)

      had_escalated_label = false
      issue.with_lock do
        return false unless draft_restart_identity(issue) == expected_identity
        return false unless authorized_draft_restart?(project, issue, pr_data, events)

        had_escalated_label = issue.has_label?(PAID_ESCALATED_LABEL)
        if issue.escalated_phase?
          issue.clear_escalation!(draft: true)
        else
          restart_non_escalated_draft(issue)
        end
      end
      remove_escalated_label_from_github(project, issue) if had_escalated_label

      invalidate_pr_progress_state(issue)
      logger.info(message: "pr_scanner.phase_restarted", project_id: project.id,
        pr_number: issue.github_number, previous_phase: issue.pr_review_phase_before_last_save)
      true
    end

    def draft_restart_identity(issue)
      [ issue.pr_review_phase, *draft_restart_boundary(issue) ]
    end

    def restart_non_escalated_draft(issue)
      reset_at = Time.current
      issue.update!(
        pr_review_phase: "restarted",
        pr_ready_cycle_started_at: nil,
        pr_ready_cycle_head_sha: nil,
        pr_escalation_reason: nil,
        awaiting_approval_since: nil,
        draft_review_count: 0,
        pr_followup_count: 0,
        review_goal_retry_count: 0,
        review_goal_retry_reset_at: reset_at,
        operational_failure_reset_at: reset_at,
        ci_retry_requested_at: nil,
        labels: issue.labels - [ PAID_ESCALATED_LABEL ]
      )
    end

    def authorized_draft_restart?(project, issue, pr_data, events)
      return false if issue.escalated_phase? && issue.local_control_state?

      boundary, head_sha = draft_restart_boundary(issue)
      return false if boundary.blank? || head_sha.blank?
      return false unless pr_head_sha(pr_data) == head_sha

      events.any? do |event|
        event.event == :converted_to_draft &&
          event.created_at && event.created_at >= boundary &&
          project.trusted_github_user?(event.actor_login)
      end
    end

    def draft_restart_boundary(issue)
      if issue.escalated_phase?
        [ issue.pr_escalation_started_at, issue.pr_escalation_head_sha ]
      else
        [ issue.pr_ready_cycle_started_at, issue.pr_ready_cycle_head_sha ]
      end
    end

    def draft_transition_events(project, issue)
      Automation::Signals::ProviderContext.for(project).work_item_provider.fetch_issue_timeline(
        repo: project.full_name, number: issue.github_number
      )
    rescue Automation::Providers::WorkItemProvider::ProviderError => e
      logger.warn(message: "pr_scanner.draft_transition_history_unavailable", project_id: project.id,
        pr_number: issue.github_number, error_class: e.class.name, error: e.message)
      []
    end

    # @spec PR-ESCALATION-008 @spec PR-ESCALATION-032
    def escalation_dismissal_details(issue, progress_state:)
      return unless issue.escalated_phase?
      return "Owner dismissed escalation by removing paid-escalated" if escalation_label_removed_by_owner?(issue)

      case issue.pr_escalation_reason
      when Issue::PR_ESCALATION_REASON_OPERATIONAL_FAILURES
        return unless progress_state.consecutive_operational_failures.zero?

        "Operational escalation auto-dismissed after failure signals recovered"
      when Issue::PR_ESCALATION_REASON_FAILURE_STREAK
        return unless failure_streak_recovered?(issue)

        "Failure-streak escalation auto-dismissed after current-head progress recovered"
      end
    end

    # Strips the paid-escalated label on GitHub when a PR leaves the escalated
    # phase via a draft restart. Without this, the label persists on GitHub and
    # is re-synced into the local labels array, leaving the PR visually flagged
    # as escalated even though automation has already resumed work on it.
    # Best-effort: a removal failure must not abort the restart.
    def remove_escalated_label_from_github(project, issue)
      pull_request_collector(project).remove_label(issue:, label: PAID_ESCALATED_LABEL)
    end

    # @spec PR-ESCALATION-008 @spec PR-ESCALATION-032
    def escalation_dismissed?(issue)
      return false unless issue.escalated_phase?
      return false if escalation_transition_pending?(issue)
      return true if escalation_label_removed_by_owner?(issue)
      return false unless issue.has_label?(PAID_ESCALATED_LABEL)
      progress_state = pr_progress_state(issue.project, issue)
      case issue.pr_escalation_reason
      when Issue::PR_ESCALATION_REASON_OPERATIONAL_FAILURES
        progress_state.consecutive_operational_failures.zero?
      when Issue::PR_ESCALATION_REASON_FAILURE_STREAK
        failure_streak_recovered?(issue)
      else
        false
      end
    end

    def failure_streak_recovered?(issue)
      observed = live_pr_states[issue.id]
      return false if observed&.dig(:head_sha).blank?

      progress_state = (@failure_streak_recovery_states[issue.id] ||= PullRequests::ProgressState.call(
        project: issue.project,
        issue:,
        current_head_sha: observed[:head_sha],
        current_head_updated_at: observed[:head_updated_at],
        require_current_head_review: true
      ))
      progress_state.consecutive_unsuccessful_automatic_runs.zero? &&
        progress_state.last_meaningful_progress_run_id.present? &&
        failure_streak_feedback_clear?(issue, observed)
    end

    def failure_streak_feedback_clear?(issue, observed)
      return @failure_streak_feedback_states[issue.id] if @failure_streak_feedback_states.key?(issue.id)

      project = issue.project
      client = project.client
      reviews = client.pull_request_reviews(project.full_name, issue.github_number)
      unresolved_threads = client.review_threads(project.full_name, issue.github_number).reject { |thread| thread[:is_resolved] }
      checks = client.check_runs_for_ref(project.full_name, observed.fetch(:head_sha))
      @failure_streak_feedback_states[issue.id] = no_outstanding_review_feedback?(
        project, client, issue, reviews, checks: checks, pr_data: observed[:pr_data], unresolved_threads: unresolved_threads
      )
    rescue GithubClient::Error => error
      logger.warn(message: "pr_scanner.failure_streak_feedback_unavailable", project_id: project.id,
        pr_number: issue.github_number, error_class: error.class.name)
      @failure_streak_feedback_states[issue.id] = false
    end

    def failure_streak_recovery_evidence(issue)
      return unless issue.pr_escalation_reason == Issue::PR_ESCALATION_REASON_FAILURE_STREAK
      return unless failure_streak_recovered?(issue)

      state = @failure_streak_recovery_states.fetch(issue.id)
      {
        head_sha: live_pr_states.dig(issue.id, :head_sha),
        review_run_id: state.last_meaningful_progress_run_id,
        review_completed_at: state.last_meaningful_progress_run_completed_at
      }
    end

    # The dismissal signal is a trusted user's *removal event*, not the label's
    # absence. Absence has two causes that look identical on the PR: the owner
    # removed it, or it never landed — MarkEscalatedActivity logs and continues
    # when the GitHub label write fails, and the next sync overwrites the local
    # labels from GitHub, erasing a label that was only ever local. Reading that
    # as a dismissal would grant a full counter reset and a permanent token-cap
    # override nobody asked for.
    #
    # The replay is bounded to the current escalation cycle via
    # `pr_escalation_started_at`: an `unlabeled` event from a previous cycle
    # (which the owner already dismissed) must not read as a fresh owner
    # removal on a subsequent re-escalation whose own label write failed. In
    # that combination the PR would otherwise oscillate escalate ->
    # auto-dismiss -> re-escalate with a fresh failure budget every cycle. When
    # the marker is missing (older escalations that predate stamping), the
    # bound is treated as "no dismissal" — the safer default.
    #
    # The local label is checked first as a cheap precondition so the event
    # history is only fetched for PRs that actually look dismissed, and the
    # result is memoized per scan pass (reset in #execute).
    # @spec PR-ESCALATION-009 @spec PR-ESCALATION-019
    def escalation_label_removed_by_owner?(issue)
      return false if issue.local_control_state?
      return false if issue.has_label?(PAID_ESCALATED_LABEL)
      return @escalation_label_removals[issue.id] if @escalation_label_removals.key?(issue.id)
      return @escalation_label_removals[issue.id] = false if issue.pr_escalation_started_at.blank?

      @escalation_label_removals[issue.id] = Automation::LabelPolicy.trusted_user_removed_label?(
        issue.project, issue, PAID_ESCALATED_LABEL,
        after: issue.pr_escalation_started_at
      )
    end

    # The label is a projection of the hold, so it is reconciled rather than
    # trusted. A PR can be escalated with the label absent two ways: the write
    # failed when it escalated, or someone without permission removed it.
    # Neither is a dismissal, and leaving the label off would hold the PR while
    # GitHub showed nothing — the invisible stop this segment exists to
    # prevent. The local mirror is only updated when GitHub accepts the write,
    # so a failure is retried on the next scan instead of being papered over.
    # @spec PR-ESCALATION-021
    def reapply_escalation_label_if_missing(project, client, issue)
      return if issue.local_control_state?
      return if issue.has_label?(PAID_ESCALATED_LABEL)
      return if escalation_label_removed_by_owner?(issue)

      client.add_labels_to_issue(project.full_name, issue.github_number, [ PAID_ESCALATED_LABEL ])
      issue.update!(labels: issue.labels + [ PAID_ESCALATED_LABEL ])
      logger.info(
        message: "pr_review.escalation_label_reapplied",
        project_id: project.id,
        pr_number: issue.github_number
      )
    rescue GithubClient::Error => e
      logger.warn(
        message: "pr_review.escalation_label_reapply_failed",
        project_id: project.id,
        pr_number: issue.github_number,
        error: e.message
      )
    end

    def escalation_transition_pending?(issue)
      issue.last_pr_scan_at.blank?
    end

    # Detect when a user marks a draft PR as ready on GitHub without going
    # through Paid's MarkPrReadyActivity. Advances the local phase to "ready"
    # so that ready-phase automation (merge-conflict handling, auto-merge,
    # review-goal evaluation) kicks in. Only applies to draft/restarted
    # phases — escalated and merged are intentional local states that should
    # not be overwritten by GitHub draft status alone.
    def maybe_advance_to_ready(project, issue, pr_data)
      return false if pr_data.nil?
      return false if pr_data.draft
      return false unless issue.draft_phase?

      previous_phase = issue.pr_review_phase
      issue.with_lock do
        return false unless issue.draft_phase?

        issue.mark_pr_ready!(head_sha: pr_head_sha(pr_data), expected_phase: issue.pr_review_phase)
      end
      invalidate_pr_progress_state(issue)

      logger.info(
        message: "pr_scanner.phase_advanced_to_ready",
        project_id: project.id,
        pr_number: issue.github_number,
        previous_phase: previous_phase
      )

      true
    end

    def skip_unchanged_pr?(project, issue)
      return false unless issue.last_pr_scan_at
      return false if issue.technical_merge_blockers.present? && issue.updated_at > issue.last_pr_scan_at
      return false if issue.github_updated_at >= issue.last_pr_scan_at
      return false if recently_completed_run?(project, issue)
      return false if scan_age_exceeds_ceiling?(project, issue)

      logger.debug(
        message: "pr_scanner.skipped_unchanged",
        project_id: project.id,
        pr_number: issue.github_number,
        last_pr_scan_at: issue.last_pr_scan_at,
        github_updated_at: issue.github_updated_at
      )

      true
    end

    def review_environment_waiting?(result)
      triggers = result.is_a?(Hash) ? result[:triggers] : nil
      triggers.present? && triggers.all? { |trigger| trigger[:type] == "review_environment_unavailable" }
    end

    # Draft/restarted PRs need a time-based rescan floor because they wait on
    # signals that do not bump GitHub's `updated_at` (bot review requests, CI
    # state transitions, review-goal retry timers).
    #
    # Bot-authored ready-phase PRs (e.g. Dependabot) also need periodic
    # re-evaluation: the first scan may stamp `last_pr_scan_at` while CI is
    # still pending, and CI transitions to green do not update the PR's
    # `updated_at` on GitHub. Without this escape hatch the skip-unchanged
    # optimization prevents the scanner from ever reconsidering them.
    #
    # Human-authored ready/escalated PRs face the same problem regardless of
    # auto_merge_mode: CI transitions from pending to green/red, review
    # comments, and merge-conflict onset do not update the PR's `updated_at`
    # on GitHub. Without this escape hatch a PR scanned while CI is pending
    # is permanently skipped, blocking follow-up runs for CI failures, review
    # feedback, or merge conflicts until someone pushes a commit.
    def scan_age_exceeds_ceiling?(project, issue)
      draft_or_restarted = issue.pr_review_phase.in?(%w[draft restarted])
      bot_ready_for_merge = issue.pr_review_phase == "ready" &&
        third_party_bot_author?(project, issue.github_creator_login) &&
        project.auto_merge_dependabot?
      human_ready = issue.pr_review_phase == "ready" &&
        !third_party_bot_author?(project, issue.github_creator_login)
      # Escalated PRs qualify regardless of author: recovery is only ever
      # detected inside the scan, so a PR whose GitHub updated_at has stopped
      # advancing would otherwise be skipped forever and never recover.
      # @spec PR-ESCALATION-020
      escalated = issue.escalated_phase?

      return false unless draft_or_restarted || bot_ready_for_merge || human_ready || escalated

      ceiling = SCAN_STALENESS_MULTIPLIER * project.poll_interval_seconds
      stale = issue.last_pr_scan_at < ceiling.seconds.ago

      if stale
        logger.info(
          message: "pr_scanner.scan_age_ceiling_exceeded",
          project_id: project.id,
          pr_number: issue.github_number,
          last_pr_scan_at: issue.last_pr_scan_at,
          ceiling_seconds: ceiling
        )
      end

      stale
    end

    # Escalated PRs are excluded: this branch bypasses scan_pr entirely, so
    # including them would queue create_pr follow-ups on a PR that is being
    # held for its owner — the runaway loop the escalated phase now prevents.
    # @spec PR-ESCALATION-001
    def merge_conflict_rescan_needed?(project, issue)
      Automation::FeatureActivation.pull_request_feature_enabled?(project:, pull_request: issue, feature: "auto_fix_merge_conflicts") &&
        issue.pr_review_phase == "ready" &&
        !followup_limit_reached?(project, issue) &&
        !total_followup_limit_reached?(project, issue)
    end

    def scan_merge_conflict_only(project, client, issue)
      return :skipped if active_run_exists?(project, issue)

      check_rate_budget!(client)
      pr_data = fetch_pr_data(client, project, issue)
      return :skipped if pr_data.nil?

      triggers = check_merge_conflicts(project, issue, pr_data)
      return nil if triggers.empty?

      log_triggers(project, issue, triggers)

      {
        issue_id: issue.id,
        pr_number: issue.github_number,
        triggers: triggers,
        phase: issue.pr_review_phase,
        labels_to_remove: [],
        current_followup_count: issue.pr_followup_count
      }
    end

    def recently_completed_run?(project, issue)
      pr_run_history_scope(project, issue)
        .where("completed_at >= ?", issue.last_pr_scan_at)
        .exists?
    end

    def active_run_exists?(project, issue)
      pr_run_history_scope(project, issue)
        .where(status: AgentRun::UNFINISHED_STATUSES)
        .where(goal: "create_pr")
        .exists?
    end

    def pr_auto_continue_token_limit_breach(project, issue, budget: pr_auto_continue_token_limit_budget(project, issue))
      return if project.pr_escalation_limits_suspended?

      budget if PullRequests::TokenBudget.breached?(budget)
    end

    # @spec PR-ESCALATION-007
    def pr_auto_continue_token_limit_budget(project, issue)
      PullRequests::TokenBudget.call(project: project, pr_number: issue.github_number, issue: issue)
    end

    def pr_progress_state(project, issue, current_head_sha: nil, current_head_updated_at: nil,
      current_head_resolved: nil)
      @pr_progress_states ||= {}
      cache = (@pr_progress_states[issue.id] ||= {})
      cache_key = if current_head_sha.present?
        [ current_head_sha, current_head_updated_at, current_head_resolved ]
      else
        :default
      end
      cache[cache_key] ||= PullRequests::ProgressState.call(
        project:,
        issue:,
        current_head_sha:,
        current_head_updated_at:,
        current_head_resolved:
      )
      # Once we know the live PR head SHA, promote that result to the default
      # cache entry so later callers in the same scan don't reuse a stale
      # pre-fetch snapshot. A SHA mismatch alone is enough to prove progress
      # for runs that recorded result_commit_sha; only nil-result runs need the
      # extra head commit timestamp.
      if current_head_sha.present?
        cache[:default] = cache[cache_key]
      end
      cache[cache_key]
    end

    def serialized_pr_progress_state(project, issue)
      progress_state = pr_progress_state(project, issue)

      {
        issue_id: issue.id,
        consecutive_unsuccessful_automatic_runs: progress_state.consecutive_unsuccessful_automatic_runs,
        consecutive_operational_failures: progress_state.consecutive_operational_failures,
        last_meaningful_progress_at: progress_state.last_meaningful_progress_at,
        latest_automatic_run_at: progress_state.latest_automatic_run_at,
        latest_unsuccessful_run_at: progress_state.latest_unsuccessful_run_at,
        latest_unsuccessful_run_goal: progress_state.latest_unsuccessful_run_goal,
        latest_unsuccessful_run_status: progress_state.latest_unsuccessful_run_status
      }
    end

    def invalidate_pr_progress_state(issue)
      @pr_progress_states&.delete(issue.id)
      issue.invalidate_pr_progress_state_cache! if issue.respond_to?(:invalidate_pr_progress_state_cache!)
    end

    # After the scan detects triggers, we know whether the current PR head
    # still has unresolved issues a create_pr would address. If it does, a
    # completed create_pr that pushed this head did NOT actually resolve the
    # triggering condition. Recompute the progress state with
    # current_head_resolved: false so that run does not falsely reset the
    # failure streak (#3271).
    def apply_head_resolution_to_progress_state!(project, issue, result)
      return unless result.is_a?(Hash)
      return unless unresolved_create_pr_triggers?(result[:triggers])

      head_info = live_pr_states[issue.id]
      return unless head_info && head_info[:head_sha].present?

      invalidate_pr_progress_state(issue)
      pr_progress_state(project, issue,
        current_head_sha: head_info[:head_sha],
        current_head_updated_at: head_info[:head_updated_at],
        current_head_resolved: false)
    end

    # Trigger types that indicate the PR head still has issues a create_pr
    # follow-up would address. Pending-review triggers are excluded because
    # they lead to review runs, not create_pr runs.
    UNRESOLVED_CREATE_PR_TRIGGER_TYPES = %w[
      ci_failure
      changes_requested
      review_bot_comments
      review_bot_threads
      review_threads
      conversation_comments
      merge_conflicts
      actionable_labels
    ].freeze

    def unresolved_create_pr_triggers?(triggers)
      Array(triggers).any? { |t| UNRESOLVED_CREATE_PR_TRIGGER_TYPES.include?(t[:type].to_s) }
    end

    def pr_head_sha(pr_data)
      pr_data&.head&.sha
    end

    def pr_base_sha(pr_data)
      pr_data&.base&.sha
    end

    def pr_head_commit_timestamp(client, project, issue, pr_data)
      fetch_head_commit_date(client, project, issue, pr_data)
    end

    # Returns the failure-streak limit for the gate currently being enforced.
    # Draft-phase checks use max_draft_review_rounds; ready/escalated checks
    # use max_pr_followup_runs. This keeps phase-specific retry semantics
    # intact even though the streak itself is phase-agnostic.
    def pr_failure_limit(project, issue)
      return 0 if !issue.pr_review_phase.in?(%w[draft restarted]) && project.pr_escalation_limits_suspended?

      limit = if issue.pr_review_phase.in?(%w[draft restarted])
        project.max_draft_review_rounds
      else
        project.max_pr_followup_runs
      end

      return 0 if limit == 0
      value = limit.to_i
      value.positive? ? value : DEFAULT_CONSECUTIVE_UNSUCCESSFUL_PR_RUNS
    end

    def failure_streak_limit_reached?(project, issue, progress_state = pr_progress_state(project, issue))
      return false unless progress_state.escalation_worthy?(limit: pr_failure_limit(project, issue))
      return false if suppress_failure_streak_for_review_retry?(project, issue, progress_state)

      true
    end

    def failure_streak_reason(project, issue, progress_state = pr_progress_state(project, issue))
      streak = progress_state.consecutive_unsuccessful_automatic_runs

      if progress_state.latest_unsuccessful_review?
        "No meaningful progress after #{streak} consecutive unsuccessful automatic runs (latest run was review)"
      elsif issue.draft_phase?
        "No meaningful progress after #{streak} consecutive unsuccessful automatic runs in the current PR cycle"
      else
        "No meaningful progress after #{streak} consecutive unsuccessful automatic runs"
      end
    end

    def operational_failure_reason
      "No meaningful progress after " \
        "#{MAX_CONSECUTIVE_OPERATIONAL_FAILURES} consecutive provider/infrastructure failures"
    end

    def review_goal_retry_escalation_reason(project, issue, progress_state: nil)
      "Review-goal retry budget exhausted with no meaningful progress " \
        "(#{review_goal_consecutive_failure_count(project, issue, progress_state:)} consecutive failures)"
    end

    def followup_limit_reached?(project, issue, progress_state = pr_progress_state(project, issue))
      return false unless issue.pr_review_phase.in?(%w[ready escalated])
      return false if suppress_followup_limit_for_review_failures?(project, issue, progress_state)

      no_progress_stuck?(project, issue, progress_state)
    end

    def suppress_followup_limit_for_review_failures?(project, issue, progress_state)
      return false unless progress_state.latest_unsuccessful_review?

      !review_goal_retry_limit_requires_escalation?(project, issue, progress_state:)
    end

    # When the newest failed automatic PR run was a paid_agent review-goal run
    # that still has retry budget remaining, let the retry flow continue rather
    # than escalating on the broader unified PR streak. This preserves the
    # single cross-phase streak for true "stuck" PRs while still giving the
    # review-goal retry path a chance to recover first.
    def suppress_failure_streak_for_review_retry?(project, issue, progress_state)
      return false unless progress_state.latest_unsuccessful_review?
      return false unless review_goal_retry_needed?(project, issue, progress_state:)

      !review_goal_retry_limit_requires_escalation?(project, issue, progress_state:)
    end

    # Circuit breaker: if the last N automatic follow-up runs on this PR
    # all failed due to operational issues (provider exhaustion, wall-clock
    # timeout, auth expiry, rate limiting), escalate to the owner. These
    # are infrastructure failures the agent cannot fix by retrying — they
    # indicate a systemic problem (all providers down, quota exceeded, etc.)
    # that requires human intervention.
    #
    # This breaker applies across all phases and checks for
    # infrastructure-class failures specifically. A run that
    # failed due to a code error won't trip this breaker because a retry
    # with different code changes might succeed.
    #
    # Exception: purely transient provider/infra outages (rate limits,
    # circuit-open, provider exhaustion) are excluded from escalation even
    # when they form the entire streak. A human reviewer cannot fix a
    # temporary provider outage — automated retries will succeed once
    # capacity returns. Only escalate when at least one failure in the
    # streak is non-transient (e.g. auth expiry, task-level timeout).
    def operational_failure_breaker?(project, issue, progress_state = pr_progress_state(project, issue))
      return false if issue.escalated_phase?
      return false unless operational_failure_eligible?(progress_state)

      escalation_confirmed?(issue)
    end

    def no_progress_stuck?(project, issue, progress_state = pr_progress_state(project, issue))
      limit = no_progress_stuck_limit(project, issue, progress_state)
      return false if limit <= 0

      progress_state.stuck?(
        limit:,
        confirmations: issue.stuck_confirmation_count.to_i,
        required_confirmations: REQUIRED_STUCK_CONFIRMATIONS
      )
    end

    def no_progress_stuck_limit(project, issue, progress_state)
      if progress_state.latest_unsuccessful_review? &&
          review_goal_retry_limit_requires_escalation?(project, issue, progress_state:)
        return review_goal_max_retries(project)
      end
      return 0 unless failure_streak_limit_reached?(project, issue, progress_state)

      pr_failure_limit(project, issue)
    end

    # Returns true when the latest finished automatic review-goal run in the
    # current cycle ended in a retryable failure status. Only applies when the
    # paid_agent review method is enabled (review-goal runs are how paid_agent
    # posts reviews).
    def review_goal_retry_needed?(project, issue, progress_state: nil)
      return false unless project.review_enabled?
      return false unless project.review_method_enabled?("paid_agent")

      # Don't retry while a review-goal run is already queued or running.
      return false if review_run_in_progress?(project, issue)

      latest_run = latest_finished_automatic_review_run(project, issue, progress_state:)
      return false unless latest_run&.status&.in?(REVIEW_GOAL_RETRYABLE_FAILURE_STATUSES)

      # Don't retry when the run already posted a review on the PR. The agent
      # may fail after posting (e.g. container timeout, spec failure) but the
      # review content is already visible — retrying would post a duplicate.
      return false if latest_run.review_posted_at.present?

      true
    end

    def review_goal_retry_purpose(project, issue, progress_state: nil)
      latest_run = latest_finished_automatic_review_run(project, issue, progress_state:)
      latest_run&.external_metadata.to_h["tdd_review_purpose"]
    end

    def last_completed_run(project, issue)
      pr_run_history_scope(project, issue)
        .completed
        .order(completed_at: :desc)
        .first
    end

    def completed_focused_runs_for(project, issue)
      pr_run_history_scope(project, issue)
        .where(goal: "create_pr")
        .where.not(focus: "general")
        .completed
        .order(completed_at: :desc)
    end

    def pr_run_history_scope(project, issue)
      AgentRun.pr_history_scope(project:, issue:, pr_number: issue.github_number)
    end

    def latest_completed_focused_run(project, issue)
      completed_focused_runs_for(project, issue)
        .includes(:quality_metrics)
        .first
    end

    def focus_resolution_pending?(focused_run)
      return false unless focus_resolution_attribution_enabled?(focused_run.focus)

      metric = focused_run.quality_metrics.find { |quality_metric| quality_metric.metric_type == "automated" }
      metric.blank? || !metric.scores.to_h.key?("focus_resolved")
    end

    def focus_resolution_attribution_enabled?(focus)
      FOCUS_RESOLUTION_ATTRIBUTION_FOCUSES.include?(focus.to_s)
    end

    def record_focus_resolution(project, client, issue) # @spec FOCUSED-RUN-005
      focused_run = latest_completed_focused_run(project, issue)
      return unless focused_run && focus_resolution_pending?(focused_run)

      score_updates = focus_resolution_scores(project, client, issue, focused_run)
      return if score_updates.nil?

      metric = QualityMetric.find_or_initialize_by(
        agent_run: focused_run,
        metric_type: "automated"
      )
      metric.assign_attributes(
        prompt_version: focused_run.prompt_version,
        feedback_source: "system",
        scores: (metric.scores || {}).merge(score_updates)
      )
      metric.save! if metric.changed?

      composite_score = QualityMetrics::CalculateCompositeScore.call(agent_run: focused_run)
      return unless metric.composite_score != composite_score

      metric.update!(composite_score:)
    end

    def focus_resolution_scores(project, client, issue, focused_run)
      case focused_run.focus
      when "ci_fix"
        ci_focus_resolution_scores(project, client, issue)
      when "review_feedback"
        review_feedback_resolution_scores(project, client, issue, focused_run)
      when "merge_conflict"
        merge_conflict_resolution_scores(project, client, issue)
      when "conversation"
        conversation_resolution_scores(project, client, issue, focused_run)
      when "issue_implementation"
        issue_implementation_resolution_scores(project, client, issue, focused_run)
      when "label_action"
        label_action_resolution_scores(project, issue)
      end
    end

    def ci_focus_resolution_scores(project, client, issue)
      pr_data = fetch_pr_data(client, project, issue)
      return nil if pr_data.nil?

      checks = fetch_check_runs(client, project, pr_data)
      return nil if checks.nil? || checks_pending?(checks)

      score = all_checks_green?(checks) ? 1.0 : 0.0
      { "focus_resolved" => score, "ci_passed" => score }
    end

    def review_feedback_resolution_scores(project, client, issue, focused_run)
      pr_data = fetch_pr_data(client, project, issue)
      return nil if pr_data.nil?

      checks = fetch_check_runs(client, project, pr_data)
      return nil if checks.nil?

      reviews = fetch_reviews(client, project, issue)
      return nil if reviews.nil?

      unresolved_threads = fetch_unresolved_threads(client, project, issue)
      return nil if unresolved_threads.nil?

      triggers = []
      triggers.concat(human_review_thread_triggers(project, unresolved_threads))
      triggers.concat(check_review_bot_status(reviews, unresolved_threads,
        project: project, last_run: focused_run, client: client, issue: issue))
      triggers.concat(check_non_enabled_bot_reviews(reviews, unresolved_threads,
        project: project, last_run: focused_run, client: client, issue: issue))
      triggers.concat(standalone_review_feedback_from_reviews(project, reviews, focused_run, issue: issue, client: client))
      triggers.concat(changes_requested_from_reviews(project, reviews, focused_run))
      triggers.concat(check_conversation_comments(client, project, issue, focused_run, pr_data:))
      triggers.concat(non_bot_review_gate_triggers(project, issue, pr_data, reviews, checks))

      { "focus_resolved" => triggers.empty? ? 1.0 : 0.0 }
    end

    def merge_conflict_resolution_scores(project, client, issue)
      pr_data = fetch_pr_data(client, project, issue)
      return nil if pr_data.nil? || pr_data.mergeable.nil?

      { "focus_resolved" => pr_data.mergeable ? 1.0 : 0.0 }
    end

    def conversation_resolution_scores(project, client, issue, focused_run)
      pr_data = fetch_pr_data(client, project, issue)
      return nil if pr_data.nil?

      triggers = check_conversation_comments(client, project, issue, focused_run, pr_data:)
      { "focus_resolved" => triggers.empty? ? 1.0 : 0.0 }
    end

    def issue_implementation_resolution_scores(project, client, issue, focused_run)
      pr_data = fetch_pr_data(client, project, issue)
      return nil if pr_data.nil? || pr_data.mergeable.nil?

      checks = fetch_check_runs(client, project, pr_data)
      return nil if checks.nil? || checks_pending?(checks)

      unresolved_threads = fetch_unresolved_threads(client, project, issue)
      return nil if unresolved_threads.nil?

      reviews = fetch_reviews(client, project, issue)
      return nil if reviews.nil?

      ci_passed = all_checks_green?(checks) ? 1.0 : 0.0
      resolved = ci_passed == 1.0 &&
        human_review_thread_triggers(project, unresolved_threads).empty? &&
        standalone_review_feedback_from_reviews(project, reviews, focused_run, issue: issue, client: client).empty? &&
        changes_requested_from_reviews(project, reviews, focused_run).empty? &&
        check_conversation_comments(client, project, issue, focused_run, pr_data:).empty? &&
        check_actionable_labels(project, issue).empty? &&
        check_merge_conflicts(project, issue, pr_data).empty?

      {
        "focus_resolved" => resolved ? 1.0 : 0.0,
        "ci_passed" => ci_passed
      }
    end

    def label_action_resolution_scores(project, issue)
      triggers = check_actionable_labels(project, issue)
      { "focus_resolved" => triggers.empty? ? 1.0 : 0.0 }
    end

    def fetch_pr_data(client, project, issue)
      return fetch_upstream_pr_data(client, project, issue) if issue.source == Issue::UPSTREAM_PULL_REQUEST_SOURCE

      pull_request_collector(project, client:).fetch_pull_request(issue:)
    end

    # @spec UPSTREAM-GATE-006
    def fetch_upstream_pr_data(client, project, issue)
      upstream_client = project.git_push_fallback_client || client
      upstream_client.pull_request(project.upstream_full_name, issue.github_number)
    rescue GithubClient::AuthenticationError
      raise
    rescue GithubClient::Error => e
      logger.warn(
        message: "pr_scanner.fetch_upstream_pr_failed",
        project_id: project.id,
        pr_number: issue.github_number,
        error: e.message
      )
      nil
    end

    # --- CI checks ---

    def fetch_check_runs(client, project, pr_data)
      return [] unless pr_data

      key = [ project.id, pr_data.number, pr_data.head.sha, pr_data.draft ]
      return check_run_results[key] if check_run_results.key?(key)

      check_run_results[key] = pull_request_collector(project).fetch_check_runs(pr_data:)
    end

    # Cooldown period after requesting a CI retry. Prevents triggering another
    # retry or agent run while the rerun is still in progress.
    CI_RETRY_COOLDOWN = Ci::RetryReceipt::OBSERVATION_WINDOW
    CI_FAILURE_CONCLUSIONS = %w[failure cancelled timed_out stale].freeze

    # @spec AUTO-MERGE-014
    def ci_failure_triggers(checks, head_sha: nil)
      failed = failed_checks_from(checks)
      return [] if failed.empty?

      [ { type: "ci_failure", details: failed.map { |c| c[:name] },
          evidence: { ci_repair_evidence: Ci::RepairEvidence.call(failed),
            ci_repair_head_sha: head_sha || failed.first[:head_sha],
            ci_repair_check_runs: failed.map { |check| check.slice(:id, :name, :workflow_run_id, :run_attempt) } }.compact } ]
    end

    # Wraps ci_failure_triggers with transient failure detection and retry.
    # When all failed checks appear transient and no retry has been attempted
    # recently, reruns the failed GitHub Actions jobs and suppresses the
    # ci_failure trigger so no agent run is started.
    # @spec AUTO-MERGE-014
    def ci_failure_triggers_with_retry(checks, client:, project:, issue:)
      head_sha = live_pr_states.dig(issue.id, :head_sha)
      observing = ci_retry_cooling_down?(issue)
      receipt = Ci::RetryReceipt.new(receipt: issue.ci_retry_receipt, head_sha:, observing:, checks:)
      failed_checks = receipt.actionable(failed_checks_from(checks))
      return [] if failed_checks.empty?

      rerunnable = failed_checks.select { |check| receipt.rerunnable?(check) }
      legacy_cooldown = issue.ci_retry_receipt.blank? && observing
      if !legacy_cooldown && transient_failures?(rerunnable, client, project)
        failed_checks = attempt_ci_rerun(failed_checks, client, project, issue, head_sha:, receipt:, rerunnable:)
      end

      ci_failure_triggers(failed_checks, head_sha:)
    end

    def ci_retry_cooling_down?(issue)
      requested_at = issue.ci_retry_receipt&.fetch("requested_at", nil)
      requested_at = requested_at ? Time.iso8601(requested_at) : issue.ci_retry_requested_at
      requested_at.present? && requested_at > CI_RETRY_COOLDOWN.ago
    end

    def failed_checks_from(checks)
      return [] if checks.nil?

      completed = checks.select { |c| c[:conclusion].present? }
      completed.select { |c| CI_FAILURE_CONCLUSIONS.include?(c[:conclusion]) && !Ci::RetryReceipt.incomplete_inventory?(c) }
    end

    def transient_failures?(failed_checks, client, project)
      Ci::TransientFailure.call(
        checks: failed_checks,
        github_client: client,
        repo: project.full_name
      )
    end

    # @spec AUTO-MERGE-018
    def attempt_ci_rerun(failed_checks, client, project, issue, head_sha:, receipt:, rerunnable:)
      run_ids = rerunnable.map { |check| Ci::RetryReceipt.run_id(check) }.uniq
      requested = {}
      run_ids.each do |run_id|
        client.rerun_workflow_run(project.full_name, run_id)
        requested[run_id] = receipt.next_attempt(run_id)
        existing = issue.ci_retry_receipt || {}
        existing = {} unless existing&.fetch("head_sha", nil) == head_sha
        prior_checks = failed_checks.reject { |check| check[:workflow_run] }.filter_map do |check|
          Ci::RetryReceipt.check_identity(check) if Ci::RetryReceipt.run_id(check) == run_id
        end
        requested_at = Time.current
        receipt_state = {
          head_sha:,
          runs: existing.fetch("runs", {}).merge(requested),
          prior_checks: existing.fetch("prior_checks", {}).merge(run_id => prior_checks),
          requested_at_by_run: existing.fetch("requested_at_by_run", {}).merge(run_id => requested_at.iso8601),
          requested_at: requested_at.iso8601
        }
        issue.ci_retry_receipt = receipt_state
        issue.update_columns(ci_retry_requested_at: requested_at,
          ci_retry_receipt: receipt_state)
      rescue GithubClient::AuthenticationError, GithubClient::RateLimitError
        raise
      rescue GithubClient::Error => e
        logger.warn(
          message: "pr_scanner.ci_rerun_failed",
          project_id: project.id,
          issue_id: issue.id,
          run_id: run_id,
          error: e.message
        )
      end

      failed_checks.reject { |check| requested.key?(Ci::RetryReceipt.run_id(check)) }
    end

    def all_checks_green?(checks)
      Reviews::ChecksStatus.all_green?(checks)
    end

    def checks_pending?(checks)
      Array(checks).any? do |check|
        %w[queued in_progress pending requested waiting].include?(check[:status]) ||
          check[:conclusion].blank?
      end
    end

    # Returns pending-style triggers when an enabled non-bot review method
    # (manual or ci_action) has not yet been satisfied. These gates prevent
    # the scanner from advancing a PR when a human reviewer or a specific
    # CI action has not approved/completed.
    def non_bot_review_gate_triggers(project, issue, pr_data, reviews, checks)
      return [] unless project.review_enabled?

      triggers = []

      if project.review_method_enabled?("manual")
        reviewer = project.review_method(:manual).reviewer_login
        if reviewer.present? && !Reviews::BlockingMethodsComplete.manual_review_complete?(project:, reviews:)
          triggers << { type: "manual_review_pending", reviewer_login: reviewer,
                        details: "Awaiting approval from #{reviewer}" }
        end
      end

      if project.review_method_enabled?("ci_action") && !checks.nil?
        action_name = project.review_method(:ci_action).action_name
        if action_name.present? && !Reviews::BlockingMethodsComplete.ci_action_review_complete?(
          project: project, checks: checks, pr_data: pr_data
        )
          dispatch_needed = ci_action_dispatch_required?(issue, checks, action_name)
          triggers << { type: "ci_action_pending", action_name: action_name,
                        dispatch_required: dispatch_needed,
                        details: "Awaiting successful #{action_name} check" }
        end
      end

      triggers
    end

    def ci_action_dispatch_required?(issue, checks, action_name)
      return false unless claude_review_action?(action_name)
      return false if ci_action_dispatch_suppressed?(issue)
      return true if checks.nil? || checks.empty?

      checks.none? { |c| c[:name] == action_name.strip }
    end

    def claude_review_action?(action_name)
      action_name.strip == DispatchClaudeReviewActivity::ACTION_NAME
    end

    def ci_action_dispatch_suppressed?(issue)
      issue.ci_action_dispatched_at.present? && issue.ci_action_dispatched_at >= CI_ACTION_DISPATCH_GRACE_PERIOD.ago
    end

    # --- Review checks ---

    def fetch_unresolved_threads(client, project, issue)
      pull_request_collector(project, client:).fetch_unresolved_threads(issue:)
    end

    def human_review_thread_triggers(project, unresolved_threads)
      return [] if unresolved_threads.nil?

      trusted_threads = unresolved_threads.select do |thread|
        thread[:comments].any? do |c|
          project.trusted_github_user?(c[:author]) && !bot_user?(c[:author])
        end
      end

      return [] if trusted_threads.empty?

      [ { type: "review_threads", details: "#{trusted_threads.size} unresolved thread(s)" } ]
    end

    def review_bot_review_status_from(reviews, latest)
      return :unknown if reviews.nil?
      return :no_review if latest.nil?
      return :environment_unavailable if paid_agent_limited_review?(latest)
      return :clean if paid_agent_clean_review?(latest)

      REVIEW_BOT_CLEAN_PATTERN.match?(latest[:body]) ? :clean : :has_comments
    end

    def latest_allowed_bot_review(reviews, allowed_bot_logins)
      return nil if reviews.nil?

      bot_reviews = reviews.select do |r|
        next false unless review_bot?(r[:user_login])
        next true if allowed_bot_logins.nil?

        allowed_bot_logins.include?(r[:user_login]&.downcase)
      end
      bot_reviews.max_by { |r| r[:submitted_at] || Time.at(0) }
    end

    # @spec TDD-PR-006
    # Test review remains available when ordinary PR reviews are disabled, so
    # its dedicated reviewer identity must not be filtered by that setting.
    def tdd_paid_agent_review_logins
      ProviderSupport.provider_bot_usernames_for("paid_agent")
    end

    # Returns the login that should be explicitly requested for a review-bot
    # review, or nil when no enabled review method has a bot that accepts
    # explicit review requests. See Project#review_bot_request_login for the
    # precedence rules.
    def review_bot_request_login(project)
      project.review_bot_request_login
    end

    # Returns the ordered list of bot logins to attempt for an explicit
    # review-bot review, with the primary provider first. Forwarded into
    # the +review_bot_review_pending+ trigger as +request_logins+ so the
    # workflow can pass the full chain to +RequestReviewActivity+, which
    # falls through to a configured secondary bot when the primary is
    # rate-limited or unavailable. Returns +[]+ when no bot-backed method
    # is enabled. See Project#review_bot_request_chain.
    def review_bot_request_chain(project)
      project.review_bot_request_chain
    end

    # Review-bot logins that post feedback as a single top-level review body
    # rather than as inline review threads. These bots need the body-only
    # anti-loop guard in check_review_bot_status because thread resolution
    # cannot be used to detect "already addressed" state.
    BODY_ONLY_REVIEW_BOT_LOGINS = %w[codex paid_agent]
      .flat_map { |key| RunnerSupport::RUNNER_BOT_USERNAMES.fetch(key, []) }
      .map(&:downcase)
      .to_set
      .freeze

    BODY_ONLY_REVIEW_PROVIDER_KEYS = %w[codex paid_agent].freeze
    PAID_REVIEW_ENVIRONMENT_UNAVAILABLE_MARKER = "<!-- paid-review-environment-unavailable -->".freeze
    LEGACY_PAID_REVIEW_ENVIRONMENT_NOTICE = (
      "Limited static review: bounded dependency preparation timed out. " \
      "No local tests were run. This is not a clean review or merge authorization."
    ).freeze

    # @spec FOCUSED-RUN-012, REVIEW-PR-009
    def check_review_bot_status(reviews, unresolved_threads, project: nil, last_run: nil, client: nil, issue: nil,
      allowed_bot_logins: nil)
      allowed = allowed_bot_logins || allowed_review_bot_logins(project)
      latest = latest_allowed_bot_review(reviews, allowed)
      paid_agent_limit_reached_for_latest_review =
        paid_agent_review_limit_reached_for_review?(project, reviews, latest, issue)

      # A body-only clean comment cannot waive a limited review. Only verified
      # prepared capability can request another review, without clean credit.
      if paid_agent_limited_review?(latest)
        triggers = review_environment_recovery_triggers(project, issue, client)
        return triggers if triggers.any?

        return [ { type: "review_environment_unavailable", details: "Review environment unavailable" } ] +
          review_bot_thread_triggers(unresolved_threads, allowed_bot_logins: allowed)
      end

      # Body-only bots (Codex, paid_agent) can post their CLEAN signal as an issue
      # comment — e.g. "Codex Review: Didn't find any major issues. Bravo." —
      # which is invisible to pull_request_reviews. When such a comment is
      # the most recent body-only-bot signal on the PR, treat the bot as
      # clean regardless of any older non-clean review. Without this check,
      # the @codex review trigger loop would re-emit pending triggers
      # forever and wedge codex-only PRs in draft.
      #
      # The bypass is restricted to projects whose enabled review bots are
      # ALL body-only so a clean codex comment cannot suppress an outstanding
      # Copilot review in mixed configurations.
      if client && issue && body_only_bot_clean_comment_present?(client, project, issue, latest, allowed)
        return []
      end

      status = review_bot_review_status_from(reviews, latest)

      case status
      when :clean
        clean_review_thread_triggers(unresolved_threads, allowed_bot_logins: allowed,
          clean_review: latest, current_head_sha: live_pr_states.dig(issue&.id, :head_sha))
      when :no_review
        # Only emit a pending trigger when a requestable review bot is
        # configured. When login is nil — reviews globally disabled, or
        # only non-bot review methods (e.g. manual) are enabled — there is
        # no bot that could satisfy the trigger, so emitting it would wedge
        # the draft scanner in a perpetual "waiting for bot review" state
        # with no path out (handle_review_bot_review_pending skips the
        # RequestReviewActivity call when login is nil).
        #
        # When review_bot_request_login returns a non-paid_agent login (e.g.
        # codex), paid_agent exhaustion must not suppress the request — the
        # other bot can still complete its review cycle. Suppress only when
        # login is nil (paid_agent-only project) and rounds are exhausted;
        # the elsif branch handles that via check_paid_agent_review_status.
        #
        # Emit the full bot chain (primary first, then fallbacks) as
        # +request_logins+ so RequestReviewActivity can fall through to a
        # configured secondary bot when the primary is rate-limited or
        # unavailable. The single +request_login+ field is preserved for
        # in-flight workflow replays whose history pre-dates the chain
        # support — old workflow code reads it without falling back.
        chain = project ? review_bot_request_chain(project) : []
        if chain.any?
          [ { type: "review_bot_review_pending",
            details: "No review bot review found",
            request_login: chain.first,
            request_logins: chain } ]
        elsif project&.review_enabled? && project.review_method_enabled?("paid_agent")
          check_paid_agent_review_status(project, issue)
        else
          []
        end
      when :has_comments
        # When unresolved_threads is nil, threads were either never fetched
        # (e.g. the skip_comment_signals path) or the API call failed. We
        # cannot tell whether bot threads are truly resolved, so treat the
        # status as pending to avoid prematurely advancing the PR.
        if unresolved_threads.nil?
          # Always keep pending status when thread data is unavailable —
          # regardless of whether paid_agent rounds are exhausted. A
          # data_incomplete marker prevents the escalation check from
          # firing with incomplete information, so a transient
          # thread-fetch failure cannot trigger premature escalation.
          [ { type: "review_bot_review_pending", details: "Latest review bot review was not clean", data_incomplete: true } ]
        else
          bot_thread_triggers = review_bot_thread_triggers(unresolved_threads, allowed_bot_logins: allowed)
          body_only_pending_triggers = [
            { type: "review_bot_review_pending", details: "Latest review bot review was not clean" },
            { type: "review_bot_comments", details: "Latest review bot review generated comments (body-only)" }
          ]
          body_only_exhausted_triggers = [
            { type: "review_bot_comments", details: "Latest review bot review generated comments (body-only)" }
          ]
          if bot_thread_triggers.any?
            threaded_review_bot_triggers(project, client, issue, latest, bot_thread_triggers)
          elsif body_only_review_bot?(latest&.dig(:user_login))
            state = pull_request_collector(project, client:)
              .review_inline_comment_state(issue:, review: latest)
            if state == :unavailable
              data_incomplete_review_trigger
            elsif state == :present
              resolved_inline_review_triggers(project, issue, latest)
            elsif body_only_review_needs_followup?(latest, last_run)
              # A fresh timestamp cannot turn resolved inline comments into
              # body-only work. Apply this cutoff only after proving there
              # are no associated inline comments.
              paid_agent_limit_reached_for_latest_review ? body_only_exhausted_triggers : body_only_pending_triggers
            elsif paid_agent_limit_reached_for_latest_review
              body_only_exhausted_triggers
            elsif RunnerSupport.runner_bot_username_for?("paid_agent", latest&.dig(:user_login))
              body_only_pending_triggers + check_paid_agent_review_status(project, issue)
            else
              body_only_pending_triggers
            end
          else
            []
          end
        end
      when :unknown
        review_bot_thread_triggers(unresolved_threads, allowed_bot_logins: allowed)
      end
    end

    MAX_REVIEW_GOAL_RETRIES = 3
    REVIEW_GOAL_RETRYABLE_FAILURE_STATUSES = Reviews::AutomaticRunHistory::RETRYABLE_FAILURE_STATUSES

    # @spec CONTAINER-RUNTIME-081
    def review_environment_recovery_triggers(project, issue, client)
      return [] unless project && issue && project.review_enabled? && project.review_method_enabled?("paid_agent")
      return [] if issue.escalated_phase?

      head_sha = live_pr_states.dig(issue.id, :head_sha)
      return [] if head_sha.blank?

      attempted = ReviewDependencyImages::AutomaticSelection.fallback_attempted?(
        project: project, pr_number: issue.github_number, head_sha: head_sha
      )
      if !attempted || review_run_in_progress?(project, issue) || review_goal_retry_needed?(project, issue)
        return check_paid_agent_review_status(project, issue, environment_recovery: true)
      end

      key = [ issue.id, head_sha ]
      unless @review_environment_recoveries.key?(key)
        @review_environment_recoveries[key] = ReviewDependencyImages::AutomaticSelection.recovery_available?(
          project: project, pr_number: issue.github_number, head_sha: head_sha, input_client: client
        )
      end
      return check_paid_agent_review_status(project, issue, environment_recovery: true) if @review_environment_recoveries[key]

      context = current_head_ci_recovery_context(project, issue, client, head_sha)
      return [] unless context

      check_paid_agent_review_status(project, issue, environment_recovery: true, ci_validation_context: context)
    end

    # A successful current-head CI attempt makes validation evidence available
    # to a new reviewer; it does not decide the review or merge outcome.
    # @spec CONTAINER-RUNTIME-081
    def current_head_ci_recovery_context(project, issue, client, head_sha)
      checks = fetch_check_runs(client, project, live_pr_states.dig(issue.id, :pr_data))
      context = Reviews::CurrentHeadCiRecovery.context(checks:, head_sha:)
      return unless context
      return if Reviews::CurrentHeadCiRecovery.claimed?(project:, pr_number: issue.github_number, context:)

      context
    end

    # Returns a paid_agent_review_pending trigger when no up-to-date completed
    # automatic paid_agent review-goal run exists and the max_review_rounds
    # limit has not been reached. Unfinished automatic review runs keep
    # emitting the pending trigger so the draft-phase gate remains active
    # until the review is actually posted.
    #
    # When the most recent review-goal run ended without producing a usable
    # review (for example failed, timed out, or no_output), re-emits the
    # trigger so the scanner queues a retry — up to max_review_goal_retries
    # (default 3).
    # Returns [] when the retry limit is reached so no more review-goal runs
    # are queued (#1002). Callers separately decide whether that exhaustion
    # should escalate the PR or let another enabled bot continue review gating.
    def check_paid_agent_review_status(project, issue, progress_state: nil, environment_recovery: false, ci_validation_context: nil)
      return [] unless issue

      progress_state ||= pr_progress_state(project, issue)
      current_cycle_review_runs = attempted_automatic_review_runs(project, issue)
      unfinished_run = current_cycle_review_run_in_progress(project, issue)

      if unfinished_run
        return [ { type: "paid_agent_review_pending",
                 details: "paid_agent review run is still in progress",
                 active_run: true } ]
      end

      return [] if review_goal_retry_limit_reached?(project, issue, progress_state:)

      # When a review-goal retry is already being emitted as an explicit
      # review_goal_retry trigger, suppress the sidecar-only pending trigger
      # for mixed-bot projects so the remaining bot can keep gating the PR.
      # Paid-agent-only projects still need paid_agent_review_pending to block
      # draft exit until the retried review is posted.
      return [] if review_goal_retry_needed?(project, issue, progress_state:) &&
        !Reviews::BlockingMethodsComplete.paid_agent_sole_review_method?(project)

      # Count all finished review attempts (including failed/timed-out) toward
      # the max_review_rounds limit, but exclude retried runs because retry
      # bookkeeping marks the superseded run as retried before enqueuing its
      # replacement. Counting both would burn two rounds for one logical retry.
      # A review that never reached an agent because its prepared environment
      # was unavailable consumes no round.
      finished_count = Reviews::EnvironmentBlockedRuns.exclude(current_cycle_review_runs.finished).count
      max_rounds = project.review_method(:paid_agent).max_review_rounds

      if max_rounds.present? && finished_count >= max_rounds.to_i
        return []
      end

      if environment_recovery
        return [ { type: "paid_agent_review_pending", details: "Review requested in an isolated container",
                   ci_validation_context: ci_validation_context }.compact ]
      end

      # When review-goal runs finish without a usable review, re-emit the trigger so the
      # scanner queues a retry. The retry cap is enforced by
      # review_goal_retry_limit_reached? which callers check separately
      # to escalate when the cap is hit. This check runs before the
      # #830 "already reviewed" guard so failed/no-output reviews are retried
      # even when the last finished review attempt post-dates the last create_pr.
      # However, when the run already posted a review on the PR, the feedback is
      # visible — retrying would post a duplicate review on every scan cycle.
      latest_finished_run = latest_finished_automatic_review_run(project, issue, progress_state:)
      if latest_finished_run&.status&.in?(REVIEW_GOAL_RETRYABLE_FAILURE_STATUSES) &&
          latest_finished_run.review_posted_at.blank?
        failed_count = review_goal_consecutive_failure_count(project, issue, progress_state:)
        max_retries = review_goal_max_retries(project)
        return [ { type: "paid_agent_review_pending",
                 details: "Retrying unsuccessful review-goal run (attempt #{failed_count + 1}/#{max_retries})" } ]
      end

      # Check whether the most recent finished review-goal run (regardless of
      # success) was attempted after the last create_pr run. If so, the review
      # was already attempted for the current code — don't re-trigger.
      # Previously only checked completed runs, which let timed-out reviews
      # re-trigger on every scan cycle (#830).
      last_review_run = current_cycle_review_runs.finished
        .order(Arel.sql("COALESCE(completed_at, updated_at) DESC")).first
      last_create_pr_run = create_pr_runs_for_current_cycle(
        pr_run_history_scope(project, issue)
          .where(goal: "create_pr")
          .completed,
        issue
      ).order(completed_at: :desc).first

      if last_review_run
        review_timestamp = last_review_run.completed_at || last_review_run.updated_at
        if last_create_pr_run
          return [] if review_timestamp >= last_create_pr_run.completed_at
        else
          # No create_pr has run in the current cycle. A completed review
          # with no subsequent code changes means findings are unaddressed —
          # suppress re-triggering to avoid back-to-back review runs on
          # identical code (#1152). The workflow routes this state to a
          # create_pr follow-up instead.
          return []
        end
      end

      [ { type: "paid_agent_review_pending", details: "No paid_agent review found for PR" } ]
    end

    def runs_for_current_review_cycle(runs, issue)
      return runs unless issue.pr_review_phase == "restarted"

      reset_at = issue.review_goal_retry_reset_at
      return runs unless reset_at

      # Use the earliest known attempt timestamp instead of completion time so
      # a run queued before the restart stays in the old cycle even if it
      # starts or finishes afterward.
      runs.where(review_run_cycle_boundary.gt(reset_at))
    end

    def review_runs_for_current_cycle(review_runs, issue)
      runs_for_current_review_cycle(review_runs, issue)
    end

    def create_pr_runs_for_current_cycle(create_pr_runs, issue)
      runs_for_current_review_cycle(create_pr_runs, issue)
    end

    # Returns true when the number of consecutive unsuccessful automatic
    # paid_agent review-goal runs since the last meaningful PR progress has
    # reached the configurable retry limit. The reset boundary comes from the
    # unified PR progress model, so successful review/create_pr runs, explicit
    # human resets, and newer PR head commits all clear stale failures (#1002).
    def tdd_review_goal_retry_limit_reached?(project, issue)
      review_goal_consecutive_failure_count(project, issue) >= review_goal_max_retries(project)
    end

    def review_goal_retry_limit_reached?(project, issue, progress_state: nil)
      return false unless project&.review_enabled?
      return false unless project.review_method_enabled?("paid_agent")

      review_goal_consecutive_failure_count(project, issue, progress_state:) >= review_goal_max_retries(project)
    end

    # Escalate only when exhausting paid_agent retries leaves no other bot
    # review method that can continue gating the PR. Mixed bot projects should
    # stop retrying paid_agent but keep flowing through the remaining bot.
    def review_goal_retry_limit_requires_escalation?(project, issue, progress_state: nil)
      return false unless review_goal_retry_limit_reached?(project, issue, progress_state:)
      return false if review_run_in_progress?(project, issue)

      (project.enabled_review_methods & %w[copilot codex]).empty?
    end

    def review_run_in_progress?(project, issue)
      current_cycle_review_run_in_progress(project, issue).present?
    end

    def current_cycle_review_run_in_progress(project, issue)
      all_review_runs(project, issue)
        .where(status: AgentRun::UNFINISHED_STATUSES)
        .order(created_at: :desc)
        .first
    end

    def all_review_runs(project, issue)
      review_runs_for_current_cycle(
        pr_run_history_scope(project, issue)
          .where(goal: "review"),
        issue
      )
    end

    def attempted_automatic_review_runs(project, issue)
      Reviews::AutomaticRunHistory.attempted(project:, issue:)
    end

    def attempted_automatic_review_runs_since_retry_reset(project, issue, progress_state: nil)
      Reviews::AutomaticRunHistory.attempted_since_retry_reset(project:, issue:, progress_state:)
    end

    def latest_finished_automatic_review_run(project, issue, progress_state: nil)
      Reviews::AutomaticRunHistory.latest_finished(project:, issue:, progress_state:)
    end

    def review_goal_consecutive_failure_count(project, issue, progress_state: nil)
      consecutive_retryable_review_failures(
        attempted_automatic_review_runs_since_retry_reset(project, issue, progress_state:),
        progress_state: progress_state || pr_progress_state(project, issue)
      )
    end

    def consecutive_retryable_review_failures(scope, progress_state:, batch_size: PullRequests::ProgressState::RUN_BATCH_SIZE)
      failure_count = 0
      offset = 0
      ordered_scope = scope.finished
        .order(Arel.sql("#{PullRequests::ProgressState::RUN_TIMESTAMP_SQL} DESC, created_at DESC, id DESC"))

      loop do
        batch = ordered_scope
          .limit(batch_size)
          .offset(offset)
          .to_a
        break if batch.empty?

        batch.each do |run|
          run_time = run.completed_at || run.updated_at || run.created_at
          return failure_count if progress_state.last_meaningful_progress_at.present? &&
            run_time.present? &&
            run_time <= progress_state.last_meaningful_progress_at
          return failure_count unless run.status.in?(REVIEW_GOAL_RETRYABLE_FAILURE_STATUSES)
          return failure_count if run.review_posted_at.present?
          # A review that never reached an agent because its prepared
          # environment was unavailable is not an agent failure and spends no
          # retry allowance.
          next if Reviews::EnvironmentBlockedRuns.blocked?(run)

          failure_count += 1
        end

        break if batch.length < batch_size

        offset += batch_size
      end

      failure_count
    end

    def review_goal_max_retries(project)
      method_config = project.review_method(:paid_agent)
      retries = method_config.max_review_goal_retries
      max_rounds = method_config.max_review_rounds

      effective = retries.present? ? retries.to_i : MAX_REVIEW_GOAL_RETRIES

      if max_rounds.present?
        [ effective, max_rounds.to_i ].min
      else
        effective
      end
    end

    # Returns true when the PR's escalation-eligible stuck state has been
    # confirmed across enough scan cycles. Backed by the persisted
    # stuck_confirmation_count, which is advanced once per scan by
    # update_stuck_confirmation!.
    def escalation_confirmed?(issue)
      issue.stuck_confirmation_count.to_i >= REQUIRED_STUCK_CONFIRMATIONS
    end

    # The escalation-eligible predicate: the PR would be escalated except for
    # the scan-confirmation gate. Either the operational-failure breaker core or
    # the unified failure-streak limit has been reached. Once escalated the PR
    # is no longer eligible (dismissal returns it to a non-escalated phase).
    def escalation_eligible?(project, issue, progress_state)
      return false if issue.escalated_phase?
      # Cheap short-circuit for the common healthy-PR case: with no failures on
      # the books the PR can't be at either limit, so skip the DB-backed limit
      # lookups below (no_progress_stuck_limit queries review-run history).
      return false if progress_state.consecutive_unsuccessful_automatic_runs.zero? &&
        progress_state.consecutive_operational_failures.zero?

      operational_failure_eligible?(progress_state) ||
        no_progress_stuck_limit(project, issue, progress_state) > 0
    end

    def operational_failure_eligible?(progress_state)
      progress_state.consecutive_operational_failures >= MAX_CONSECUTIVE_OPERATIONAL_FAILURES &&
        !progress_state.all_provider_transient_outages?
    end

    # Advances the per-issue scan-confirmation count once per scan. When the PR
    # is escalation-eligible the count increments (each scan re-confirms the
    # stuck state); otherwise it resets to zero. Downtime produces no scans, so
    # the count never advances while Paid is offline.
    def update_stuck_confirmation!(project, issue)
      progress_state = pr_progress_state(project, issue)
      eligible = escalation_eligible?(project, issue, progress_state)
      current = issue.stuck_confirmation_count.to_i
      new_count = eligible ? current + 1 : 0
      return if new_count == current

      issue.update_columns(stuck_confirmation_count: new_count)
      logger.info(
        message: "pr_scanner.stuck_confirmation_updated",
        issue_id: issue.id,
        pr_number: issue.github_number,
        stuck_confirmation_count: new_count,
        escalation_eligible: eligible
      )
    end

    def review_run_cycle_boundary
      Reviews::AutomaticRunHistory.cycle_boundary
    end

    def body_only_review_bot?(login)
      return false if login.nil?

      BODY_ONLY_REVIEW_BOT_LOGINS.include?(login.downcase)
    end

    def body_only_review_provider_key_for(login)
      return nil if login.blank?

      BODY_ONLY_REVIEW_PROVIDER_KEYS.find do |provider_key|
        RunnerSupport.runner_bot_username_for?(provider_key, login)
      end
    end

    # Returns true when a clean issue comment authored by a body-only review
    # bot (e.g. Codex) can speak authoritatively for the project's review
    # configuration AND is at least as recent as that bot's latest review on
    # this PR.
    #
    # The comment-vs-review timestamp comparison prevents an older "Bravo"
    # comment from masking a newer non-clean review on a subsequent commit.
    # We intentionally do not require the bot's absolute latest issue comment
    # to be clean, because body-only bots can emit later informational
    # comments (for example setup guidance) that do not request PR changes and
    # should not suppress an earlier clean completion signal. The bypass is
    # restricted to projects whose enabled review bots are ALL body-only; in
    # mixed-bot projects (e.g. Codex + Copilot), a clean Codex comment cannot
    # suppress the pending trigger for Copilot.
    def body_only_bot_clean_comment_present?(client, project, issue, latest_review, allowed_bot_logins)
      return false if allowed_bot_logins.nil? || allowed_bot_logins.empty?
      return false unless allowed_bot_logins.subset?(BODY_ONLY_REVIEW_BOT_LOGINS)

      comments = pull_request_collector(project, client:).fetch_recent_issue_comments(issue:) || []
      bot_comments = comments.select do |c|
        login = c.user&.login&.downcase
        login && allowed_bot_logins.include?(login)
      end
      return false if bot_comments.empty?

      latest_clean_comment = bot_comments
        .select { |c| BODY_ONLY_BOT_CLEAN_COMMENT_PATTERN.match?(c.body.to_s) }
        .max_by { |c| c.created_at || Time.at(0) }
      return false unless latest_clean_comment

      provider_key = body_only_review_provider_key_for(latest_clean_comment.user&.login)
      return false if provider_key.nil?

      latest_review_provider_key = body_only_review_provider_key_for(latest_review&.dig(:user_login))
      return false if latest_review_provider_key && latest_review_provider_key != provider_key

      review_time = latest_review&.dig(:submitted_at)
      comment_time = latest_clean_comment.created_at
      return true if review_time.nil? || comment_time.nil?

      comment_time >= review_time
    rescue GithubClient::Error => e
      log_signal_error("body_only_bot_clean_comment", project, issue, e)
      false
    end

    def body_only_bot_clean_comment_supersedes_review?(client, project, issue, bot_login, latest_review)
      return false unless body_only_review_bot?(bot_login)
      return false if client.nil? || project.nil? || issue.nil?

      provider_key = RunnerSupport.runner_key_for_bot_username(bot_login)
      bot_logins = RunnerSupport.runner_bot_usernames_for(provider_key)
      body_only_bot_clean_comment_present?(client, project, issue, latest_review, bot_logins)
    rescue GithubClient::Error => e
      log_signal_error("non_enabled_body_only_bot_clean_comment", project, issue, e)
      false
    end

    # Anti-loop guard for body-only review bots: returns true when the bot's
    # latest review was submitted after the last agent run completed, meaning
    # the agent has not yet addressed the feedback. Treats missing timestamps
    # conservatively as "needs follow-up" to avoid silently dropping
    # actionable review content.
    def body_only_review_needs_followup?(latest_review, last_run)
      return false if latest_review.nil?

      submitted_at = latest_review[:submitted_at]
      return true if submitted_at.nil?

      cutoff = last_run&.completed_at
      return true if cutoff.nil?

      submitted_at > cutoff
    end

    def data_incomplete_review_trigger
      [ { type: "review_bot_review_pending", details: "Latest review comments could not be verified", data_incomplete: true } ]
    end

    def resolved_inline_review_triggers(project, issue, review)
      return [] unless RunnerSupport.runner_bot_username_for?("paid_agent", review&.dig(:user_login))

      check_paid_agent_review_status(project, issue).presence || []
    end

    def review_diff_touches_reviewed_files?(client, project, issue, review)
      return true if client.nil? || project.nil? || issue.nil?

      pull_request_collector(project, client:)
        .review_diff_touches_reviewed_files?(issue:, review:)
    end

    def review_bot_thread_triggers(unresolved_threads, allowed_bot_logins: nil)
      return [] if unresolved_threads.nil?

      review_bot_threads = unresolved_threads.select do |thread|
        thread[:comments].any? do |comment|
          next false unless review_bot?(comment[:author])
          next true if allowed_bot_logins.nil?

          allowed_bot_logins.include?(comment[:author]&.downcase)
        end
      end

      return [] if review_bot_threads.empty?

      [ { type: "review_bot_threads", details: "#{review_bot_threads.size} unresolved review bot thread(s)" } ]
    end

    # @spec FOCUSED-RUN-014
    def threaded_review_bot_triggers(project, client, issue, latest, thread_triggers)
      pending = { type: "review_bot_review_pending", details: "Latest review bot review was not clean" }
      inline_state = if client && issue
        pull_request_collector(project, client:).review_inline_comment_state(issue:, review: latest)
      else
        :unavailable
      end
      if inline_state == :unavailable
        pending[:data_incomplete] = true
      elsif inline_state == :absent
        # This body was not part of the inline-thread scope captured by a
        # no-change assessment, so it remains independently actionable.
        return [ pending, { type: "review_bot_comments", details: "Latest review bot review generated comments (body-only)" }, *thread_triggers ]
      end

      [ pending, *thread_triggers ]
    end

    # @spec FOCUSED-RUN-016
    def check_conversation_comments(client, project, issue, last_run, pr_data: nil) # @spec FOCUSED-RUN-010
      pr_data ||= fetch_pr_data(client, project, issue)
      revision = pr_head_sha(pr_data)
      return [] if revision.blank?

      cutoff = conversation_feedback_cutoff(project, issue, last_run)
      comments = pull_request_collector(project, client:)
        .fetch_recent_issue_comments(issue:, cutoff:) || []
      return [] if comments.empty?

      receipts = PullRequests::RecordOperatorAcceptanceReport.recorded_identities(pull_request: issue, revision:)

      relevant = comments.select do |c|
        login = c.user&.login
        next false if bot_user?(login)
        next false unless project.trusted_github_user?(login)
        # Defensive: treat nil created_at as potentially relevant (include it)
        next false if cutoff && c.created_at && c.created_at <= cutoff
        next false if system_generated_comment?(c.body)
        next false if c.body.to_s.strip.length < MIN_COMMENT_LENGTH
        next false if receipts.include?(PullRequests::RecordOperatorAcceptanceReport.identity_for(pull_request: issue, comment: c, revision:))

        true
      end

      return [] if relevant.empty?

      [ { type: "conversation_comments", details: "#{relevant.size} new comment(s)" } ]
    end

    # Completion cannot acknowledge feedback arriving after prompt preparation.
    # Aggregate context boundaries across eligible history because preparation
    # order and completion order can differ. Legacy runs without a preparation
    # record retain the supported completion-time/no-change behavior (#5180).
    def conversation_feedback_cutoff(project, issue, _last_run) # @spec FOCUSED-RUN-010
      conversation_scope_runs(project, issue).maximum(Arel.sql(conversation_context_cutoff_sql))
    end

    def conversation_scope_runs(project, issue)
      scope = pr_run_history_scope(project, issue)
        .where(goal: "create_pr", focus: CONVERSATION_SCOPE_FOCUSES)
        .where.not(completed_at: nil)
      scope.where(status: "completed")
        .or(scope.where(status: "no_output", error_message: "no_changes"))
    end

    def conversation_context_cutoff_sql
      <<~SQL.squish
        CASE WHEN EXISTS (
          SELECT 1 FROM agent_run_phases AS prompt_phase
          WHERE prompt_phase.agent_run_id = agent_runs.id
            AND prompt_phase.phase_key = 'prepare_pr_prompt'
        ) THEN (
          SELECT DATE_TRUNC('second', MAX(prompt_phase.started_at)) - INTERVAL '1 microsecond'
          FROM agent_run_phases AS prompt_phase
          WHERE prompt_phase.agent_run_id = agent_runs.id
            AND prompt_phase.phase_key = 'prepare_pr_prompt'
            AND prompt_phase.status = 'completed'
            AND prompt_phase.finished_at <= agent_runs.completed_at
        ) ELSE DATE_TRUNC('second', agent_runs.completed_at) - INTERVAL '1 microsecond' END
      SQL
    end

    def fetch_reviews(client, project, issue)
      observed_reviews[issue.id] = pull_request_collector(project, client:).fetch_reviews(issue:)
    end

    def changes_requested_from_reviews(project, reviews, last_run)
      return [] if reviews.nil?

      cutoff = last_run&.completed_at

      latest_by_user = reviews
        .select { |r| project.trusted_github_user?(r[:user_login]) && !bot_user?(r[:user_login]) }
        .group_by { |r| r[:user_login]&.downcase }
        .transform_values { |user_reviews| user_reviews.max_by { |r| r[:submitted_at] || Time.at(0) } }

      changes_requested = latest_by_user.values.select do |review|
        next false unless review[:state] == "CHANGES_REQUESTED"
        next false if cutoff && review[:submitted_at] && review[:submitted_at] <= cutoff

        true
      end

      return [] if changes_requested.empty?

      [ { type: "changes_requested", details: changes_requested.map { |r| r[:user_login] } } ]
    end

    # @spec FOCUSED-RUN-013
    def standalone_review_feedback_from_reviews(project, reviews, last_run, issue:, client:)
      return [] if reviews.nil?

      cutoff = last_run&.completed_at
      incomplete = false
      findings = latest_trusted_reviews(reviews, project).select do |review|
        eligible = review[:state] == "COMMENTED" && review[:body].to_s.strip.present? &&
          !paid_agent_clean_review?(review) &&
          !paid_agent_limited_review?(review) &&
          !(review_bot?(review[:user_login]) && REVIEW_BOT_CLEAN_PATTERN.match?(review[:body].to_s)) &&
          (!cutoff || review[:submitted_at].nil? || review[:submitted_at] > cutoff)
        next false unless eligible
        next true unless review_bot?(review[:user_login])

        state = pull_request_collector(project, client:).review_inline_comment_state(issue:, review:)
        incomplete ||= state == :unavailable
        state == :absent
      end
      return data_incomplete_review_trigger if incomplete
      return [] if findings.empty?

      [ { type: "standalone_review_feedback", details: findings.map { |review| review[:user_login] } } ]
    end

    def latest_trusted_reviews(reviews, project)
      reviews
        .select { |review| PromptAssembly::Trust.review_thread_author_trusted?(project, review[:user_login]) }
        .group_by { |review| review[:user_login].to_s.downcase }
        .transform_values { |author_reviews| author_reviews.max_by { |review| [ review[:submitted_at] || Time.at(0), review[:id].to_i ] } }
        .values
    end

    def check_actionable_labels(project, issue)
      action_labels = project.pr_action_labels
      return [] if action_labels.blank?

      matching = action_labels.select { |label| issue.has_label?(label) }
      return [] if matching.empty?

      [ { type: "actionable_labels", details: matching } ]
    end

    def check_merge_conflicts(project, issue, pr_data)
      return [] unless Automation::FeatureActivation.pull_request_feature_enabled?(project:, pull_request: issue, feature: "auto_fix_merge_conflicts")
      return [] unless pr_data
      return [] if pr_data.mergeable.nil? || pr_data.mergeable

      [ { type: "merge_conflicts", details: "PR has merge conflicts" } ]
    end

    # --- Owner approval check ---

    def owner_approved_or_self_authored?(project, reviews, pr_data)
      Reviews::OwnerApproval.approved_or_self_authored?(project:, reviews:, pr_data:)
    end

    # --- Review feedback gate for auto-merge ---

    # Returns true when there is no outstanding review feedback that should
    # block auto-merge. Checks the same review signals that detect_ready_triggers
    # would evaluate, so owner approval cannot bypass new findings.
    #
    # Missing checks conservatively block an enabled ci_action review gate.
    def no_outstanding_review_feedback?(project, client, issue, reviews, checks: nil, pr_data: nil,
      unresolved_threads: UNFETCHED_READY_SIGNAL)
      last_run = last_completed_run(project, issue)
      unresolved_threads = fetch_unresolved_threads(client, project, issue) if unresolved_threads.equal?(UNFETCHED_READY_SIGNAL)

      return false if human_review_thread_triggers(project, unresolved_threads).any?
      return false if check_review_bot_status(reviews, unresolved_threads,
        project: project, last_run: last_run, client: client, issue: issue).any?
      return false if standalone_review_feedback_from_reviews(project, reviews, last_run, issue: issue, client: client).any?
      return false if changes_requested_from_reviews(project, reviews, last_run).any?
      return false if check_conversation_comments(client, project, issue, last_run, pr_data:).any?
      effective_checks = checks || []
      if checks.nil?
        logger.debug(
          message: "pr_scanner.no_outstanding_review_feedback_nil_checks",
          project_id: project.id,
          pr_number: issue.github_number
        )
      end
      return false if non_bot_review_gate_triggers(project, issue, pr_data, reviews, effective_checks).any?
      return false if check_non_enabled_bot_reviews(reviews, unresolved_threads,
        project: project, last_run: last_run, client: client, issue: issue).any?

      true
    end

    # --- Blocking review method completeness gate ---
    # Lives in Reviews::BlockingMethodsComplete, shared with the
    # awaiting_approval escalation re-validation.

    # --- Stale review detection ---

    # Returns a per-PR freshness verdict: :stale when any enabled blocking
    # review signal has a stale approval — i.e. the HEAD commit was pushed
    # after the relevant reviewer's latest approval AND the post-approval
    # range contains content attributable to the PR author; :not_evaluated
    # when the post-approval range could not be classified; :fresh
    # Pairs the aggregate review-freshness state for HEAD with the list of
    # blocking approvals that actually failed freshness. Callers persist the
    # list alongside the snapshot so the Inbox can show evidence for the
    # approval(s) that triggered the stale state, not just the owner
    # approval — important when the manual review method is enabled and a
    # fresh owner re-approval coexists with a stale manual reviewer
    # approval (#4519).
    ReviewFreshnessResult = Data.define(:state, :stale_approvals)

    # otherwise. Clean base-branch merges (see AUTO-MERGE-006) carry no
    # author-side content and keep the approval fresh. Each blocking
    # signal is checked individually so that an owner re-approval cannot
    # mask a stale manual review from the configured reviewer.
    # @spec AUTO-MERGE-006
    def freshness_for_head(client, project, issue, pr_data, reviews)
      return ReviewFreshnessResult.new(state: :fresh, stale_approvals: []) if reviews.nil?

      head_committed_at = fetch_head_commit_date(client, project, issue, pr_data)
      return ReviewFreshnessResult.new(state: :fresh, stale_approvals: []) if head_committed_at.nil?

      blocking_approvals = blocking_approvals_for(project, reviews)
      return ReviewFreshnessResult.new(state: :fresh, stale_approvals: []) if blocking_approvals.empty?

      head_sha = pr_data&.head&.sha
      base_branch = pr_data&.base_ref
      return ReviewFreshnessResult.new(state: :stale, stale_approvals: blocking_approvals) if head_sha.blank? || base_branch.blank?

      collector = pull_request_collector(project, client:)

      # Each blocking approval is checked independently against HEAD: a
      # later approval at a different SHA does not expand an earlier
      # approval's freshness range. An approval whose HEAD timestamp is
      # newer than its submission is a candidate for the staleness check;
      # the post-approval range must consist entirely of content-free
      # base merges for the approval to remain fresh. Any approval that
      # fails the check keeps the PR stale.
      evaluated = blocking_approvals.map do |approval|
        [ approval, freshness_state_for_approval(
          approval: approval,
          head_committed_at: head_committed_at,
          head_sha: head_sha,
          base_branch: base_branch,
          issue: issue,
          collector: collector
        ) ]
      end

      stale_approvals = evaluated.select { |_, state| state == :stale }.map(&:first)
      state = if stale_approvals.any?
        :stale
      elsif evaluated.any? { |_, state| state == :not_evaluated }
        :not_evaluated
      else
        :fresh
      end

      ReviewFreshnessResult.new(state:, stale_approvals:)
    end

    def fetch_head_commit_date(client, project, issue, pr_data)
      pull_request_collector(project, client:).fetch_head_commit_date(issue:, pr_data:)
    end

    # Returns the latest approval {submitted_at:, commit_id:} pair for each
    # enabled blocking review signal. The owner approval is always included
    # (gated by owner_approved_or_self_authored? upstream). When the manual
    # review method is enabled, the configured reviewer_login's latest
    # approval is checked separately so a fresh owner re-approval cannot
    # mask a stale manual review.
    def blocking_approvals_for(project, reviews)
      approvals = []

      owner = owner_approval_for(project, reviews)
      approvals << owner if owner

      if project.review_method_enabled?("manual")
        reviewer = project.review_method(:manual).reviewer_login
        if reviewer.present?
          manual = latest_approval_for(project, reviews, trust_required: false) do |r|
            r[:user_login]&.downcase == reviewer.strip.downcase
          end
          approvals << manual if manual
        end
      end

      approvals
    end

    def owner_approval_stale_for_head?(project, issue, pr_data, client, reviews)
      owner_approval = owner_approval_for(project, reviews)
      return false if owner_approval.nil?
      return true unless project.review_method_enabled?("manual")

      head_committed_at = fetch_head_commit_date(client, project, issue, pr_data)
      return false if head_committed_at.nil?

      head_sha = pr_data&.head&.sha
      base_branch = pr_data&.base_ref
      return true if head_sha.blank? || base_branch.blank?

      freshness_state_for_approval(
        approval: owner_approval,
        head_committed_at: head_committed_at,
        head_sha: head_sha,
        base_branch: base_branch,
        issue: issue,
        collector: pull_request_collector(project, client:)
      ) == :stale
    end

    def owner_approval_for(project, reviews)
      latest_approval_for(project, reviews) do |r|
        r[:user_login]&.downcase == project.owner_reviewer_login&.downcase
      end
    end

    def freshness_state_for_approval(approval:, head_committed_at:, head_sha:, base_branch:, issue:, collector:)
      stale_by_timestamp = head_committed_at > approval[:submitted_at]
      return :fresh unless stale_by_timestamp

      commit_id = approval[:commit_id]
      return :stale if commit_id.blank?

      range_is_clean = collector.only_base_merge_commits_since?(
        approval_sha: commit_id,
        head_sha: head_sha,
        base_branch: base_branch,
        issue: issue
      )
      return :fresh if range_is_clean
      return :not_evaluated if collector.last_base_merge_range_status == :not_evaluated

      :stale
    end

    # Returns the most recent submitted_at timestamp, matching commit_id,
    # and the approving user's login among APPROVED reviews from trusted
    # non-bot users matching the given block filter. +nil+ when no approval
    # matches — callers fall back to their default (e.g. no owner approval
    # recorded yet).
    def latest_approval_for(project, reviews, trust_required: true)
      approvals = reviews.select do |r|
        r[:state] == "APPROVED" &&
          approval_login_allowed?(project, r[:user_login], trust_required:) &&
          !bot_user?(r[:user_login]) &&
          yield(r)
      end

      latest = approvals.filter_map { |r| r[:submitted_at] }.max
      return nil if latest.nil?

      matching = approvals.find { |r| r[:submitted_at] == latest }
      {
        submitted_at: latest,
        commit_id: matching&.dig(:commit_id),
        user_login: matching&.dig(:user_login)
      }
    end

    def approval_login_allowed?(project, login, trust_required:)
      !trust_required || project.trusted_github_user?(login)
    end

    # --- Helpers ---

    def review_bot?(login)
      RunnerSupport.runner_bot_username?(login)
    end

    # Returns the set of bot logins allowed to trigger review runs, or nil
    # when review is disabled (nil means "no filtering" in
    # latest_allowed_bot_review). An empty Set means "no bots enabled" —
    # intentionally different from nil — so latest_allowed_bot_review
    # matches nothing and callers like paid_agent_is_latest_blocker?
    # correctly return false when review is enabled but no bots are
    # configured.
    def allowed_review_bot_logins(project)
      return nil unless project&.review_enabled?

      project.enabled_review_bot_logins.presence || Set.new
    end

    def check_non_enabled_bot_reviews(reviews, unresolved_threads, project:, last_run:, client: nil, issue: nil)
      return [] unless project&.address_all_bot_reviews?

      enabled_logins = project.enabled_review_bot_logins
      all_bot_logins = RunnerSupport.all_bot_usernames
      non_enabled_logins = all_bot_logins - enabled_logins

      return [] if non_enabled_logins.empty?

      non_enabled_reviews = Array(reviews).select do |r|
        non_enabled_logins.include?(r[:user_login]&.downcase)
      end

      if non_enabled_reviews.empty?
        thread_triggers = non_enabled_bot_thread_triggers(unresolved_threads, non_enabled_logins)
        return thread_triggers if thread_triggers.empty?

        return non_enabled_bot_comment_triggers(nil, thread_triggers)
      end

      all_triggers = []
      non_enabled_reviews
        .group_by { |r| provider_key_or_login_for(r[:user_login]) }
        .each_value do |bot_reviews|
          latest = bot_reviews.max_by { |r| r[:submitted_at] || Time.at(0) }
          triggers = non_enabled_bot_triggers_for(latest, unresolved_threads, last_run,
            bot_logins: provider_bot_logins_for(latest[:user_login]),
            client: client, project: project, issue: issue)
          all_triggers.concat(triggers)
        end

      if all_triggers.empty?
        thread_triggers = non_enabled_bot_thread_triggers(unresolved_threads, non_enabled_logins)
        all_triggers.concat(non_enabled_bot_comment_triggers(nil, thread_triggers)) if thread_triggers.any?
      end

      all_triggers
    end

    def non_enabled_bot_triggers_for(latest, unresolved_threads, last_run, bot_logins:, client: nil, project: nil, issue: nil)
      return [] if latest.nil?

      bot_login = latest[:user_login]&.downcase
      source_provider = RunnerSupport.runner_key_for_bot_username(bot_login)
      if body_only_bot_clean_comment_supersedes_review?(client, project, issue, bot_login, latest)
        return []
      end

      body = latest[:body].to_s
      if REVIEW_BOT_CLEAN_PATTERN.match?(body) || paid_agent_review_clean?(body)
        return []
      end

      thread_triggers = non_enabled_bot_thread_triggers(unresolved_threads, bot_logins, source_provider: source_provider)
      if body_only_review_bot?(bot_login)
        return non_enabled_bot_comment_triggers(source_provider, thread_triggers) if body_only_review_needs_followup?(latest, last_run)
        return non_enabled_bot_comment_triggers(source_provider, thread_triggers) unless review_diff_touches_reviewed_files?(client, project, issue, latest)

        return []
      end

      return non_enabled_bot_comment_triggers(source_provider, thread_triggers, data_incomplete: true) if unresolved_threads.nil?

      return [] if thread_triggers.empty?

      non_enabled_bot_comment_triggers(source_provider, thread_triggers)
    end

    def non_enabled_bot_comment_triggers(source_provider, thread_triggers = [], data_incomplete: false)
      [
        {
          type: "review_bot_comments",
          details: "Non-configured bot review has unaddressed feedback",
          source_provider: source_provider,
          data_incomplete: data_incomplete
        }.compact,
        *thread_triggers
      ]
    end

    def non_enabled_bot_thread_triggers(unresolved_threads, non_enabled_logins, source_provider: nil)
      return [] if unresolved_threads.nil?

      bot_threads = unresolved_threads.select do |thread|
        thread[:comments].any? { |c| non_enabled_logins.include?(c[:author]&.downcase) }
      end

      return [] if bot_threads.empty?

      [ {
        type: "review_bot_threads",
        details: "#{bot_threads.size} unresolved thread(s) from non-configured bot(s)",
        source_provider: source_provider
      }.compact ]
    end

    def paid_agent_clean_review?(review)
      return false unless review.is_a?(Hash)
      return false unless RunnerSupport.runner_bot_username_for?("paid_agent", review[:user_login])

      paid_agent_review_clean?(review[:body])
    end

    # @spec REVIEW-PR-009
    def paid_agent_limited_review?(review)
      return false unless review.is_a?(Hash)
      return false unless RunnerSupport.runner_bot_username_for?("paid_agent", review[:user_login])

      body = review[:body].to_s
      body.include?(PAID_REVIEW_ENVIRONMENT_UNAVAILABLE_MARKER) ||
        body.lines.any? { |line| line.strip == LEGACY_PAID_REVIEW_ENVIRONMENT_NOTICE }
    end

    def paid_agent_review_clean?(body)
      return false if body.nil?

      body.include?(PAID_REVIEW_CLEAN_MARKER)
    end

    def paid_agent_review_limit_reached_for_review?(project, reviews, review, issue = nil)
      return false unless review.is_a?(Hash)
      return false unless RunnerSupport.runner_bot_username_for?("paid_agent", review[:user_login])

      paid_agent_review_rounds_exhausted?(project, reviews, issue)
    end

    # --- Paid-agent review round limit enforcement ---

    # Returns the configured max_review_rounds for the paid_agent method,
    # or nil when the limit is not set, paid_agent is not enabled, or
    # reviews are globally disabled.
    def paid_agent_max_review_rounds(project)
      return nil unless project.review_enabled?
      return nil unless project.review_method_enabled?("paid_agent")

      raw = project.review_method(:paid_agent).max_review_rounds
      raw.present? ? raw.to_i : nil
    end

    # Counts the number of reviews submitted by the paid_agent bot account
    # on this PR. Each review submission counts as one round regardless of
    # state (APPROVED, COMMENTED, CHANGES_REQUESTED).
    def paid_agent_review_count(reviews, issue = nil)
      return 0 if reviews.nil?

      reviews = paid_agent_reviews_for_current_cycle(reviews, issue)
      paid_agent_logins = RunnerSupport::RUNNER_BOT_USERNAMES.fetch("paid_agent", []).map(&:downcase).to_set
      reviews.count { |r| paid_agent_logins.include?(r[:user_login]&.downcase) }
    end

    # Returns true when the paid_agent review method is enabled and the
    # number of reviews from the bot account on this PR has reached or
    # exceeded the configured max_review_rounds limit.
    def paid_agent_review_rounds_exhausted?(project, reviews, issue = nil)
      max_rounds = paid_agent_max_review_rounds(project)
      return false if max_rounds.nil? || max_rounds <= 0

      paid_agent_review_count(reviews, issue) >= max_rounds
    end

    def paid_agent_reviews_for_current_cycle(reviews, issue)
      return reviews if reviews.nil?

      reset_at = issue&.review_goal_retry_reset_at
      return reviews unless issue&.pr_review_phase == "restarted" && reset_at.present?

      reviews.select do |review|
        submitted_at = review[:submitted_at]
        submitted_at.nil? || submitted_at > reset_at
      end
    end

    def paid_agent_limit_reason(project)
      max_rounds = paid_agent_max_review_rounds(project) || 0
      "the paid_agent review round limit (#{max_rounds} rounds) has been reached"
    end

    # Returns true when the latest review-bot review on this PR is from a
    # paid_agent account AND all present triggers are attributable to
    # paid_agent. In mixed-method projects, non-paid_agent bot triggers
    # (e.g. Copilot unresolved-thread triggers) must not cause escalation
    # when paid_agent's round budget is exhausted but the other bot's
    # cycle can still proceed.
    #
    # paid_agent is a body-only bot — it never creates review threads.
    # Any review_bot_threads trigger must therefore originate from a
    # different bot (e.g. Copilot). When such triggers are present the
    # remaining blocker is not paid_agent-owned, so we return false to
    # allow the other bot's cycle to continue.
    #
    # Codex is also a body-only bot and never produces review_bot_threads
    # triggers. When codex (or any other non-paid_agent body-only bot) is
    # enabled alongside paid_agent, its review cycle can still make
    # progress after paid_agent's rounds are exhausted, so escalation
    # would be premature.
    def paid_agent_is_latest_blocker?(project, reviews, pending_triggers, blocking_triggers)
      return false if reviews.nil?
      return false unless pending_triggers.any? || blocking_triggers.any?
      return false if (pending_triggers + blocking_triggers).any? { |t| t[:source_provider] && t[:source_provider] != "paid_agent" }

      has_non_paid_agent_thread_triggers = blocking_triggers.any? { |t| t[:type] == "review_bot_threads" }
      return false if has_non_paid_agent_thread_triggers

      return false if other_enabled_body_only_bots?(project)

      allowed = allowed_review_bot_logins(project)
      latest = latest_allowed_bot_review(reviews, allowed)
      return false unless latest

      RunnerSupport.runner_bot_username_for?("paid_agent", latest[:user_login])
    end

    # Returns true when the project has an enabled body-only review bot
    # other than paid_agent (e.g. codex). These bots never create review
    # threads, so their presence is invisible to the
    # review_bot_threads check above, but they can still continue the
    # automated review cycle after paid_agent's rounds are exhausted.
    def other_enabled_body_only_bots?(project)
      enabled = project.enabled_review_bot_logins
      return false if enabled.blank?

      enabled.any? do |login|
        BODY_ONLY_REVIEW_BOT_LOGINS.include?(login.downcase) &&
          !RunnerSupport.runner_bot_username_for?("paid_agent", login)
      end
    end

    def provider_bot_logins_for(login)
      provider_key = RunnerSupport.runner_key_for_bot_username(login)
      return RunnerSupport.runner_bot_usernames_for(provider_key) if provider_key.present?

      Set.new([ login&.downcase ].compact)
    end

    def provider_key_or_login_for(login)
      RunnerSupport.runner_key_for_bot_username(login) || login&.downcase
    end

    def extract_actionable_labels(triggers)
      label_trigger = triggers.find { |t| t[:type] == "actionable_labels" }
      return [] unless label_trigger

      label_trigger[:details]
    end

    def bot_user?(login)
      Reviews::BotDetection.bot_user?(login)
    end

    def paid_agent_pr_author?(project, login)
      Reviews::OwnerApproval.paid_agent_pr_author?(project:, login:)
    end

    def owner_is_pr_author?(project, pr_data)
      Reviews::OwnerApproval.author_is_owner?(project:, pr_data:)
    end

    # A PR authored by a third-party automation bot (Dependabot, Renovate,
    # github-actions) whose PRs skip Paid's review/merge flow. Excludes the
    # project's own agent bot — without this, app-backed projects whose agent
    # authors PRs as "paid-agents[bot]" had those PRs routed through the
    # review-skipping Dependabot path and never reviewed or auto-merged.
    def third_party_bot_author?(project, login)
      bot_user?(login) && !paid_agent_pr_author?(project, login)
    end

    def dependency_update_bot_author?(login)
      return false if login.blank?

      DEPENDENCY_UPDATE_BOT_AUTHORS.include?(login.downcase)
    end

    def system_generated_comment?(body)
      Activities::CompleteExistingPrRunActivity.agent_update_comment?(body)
    end

    # @spec FOCUSED-RUN-014
    def clean_review_thread_triggers(unresolved_threads, allowed_bot_logins: nil, clean_review: nil, current_head_sha: nil)
      return [] if unresolved_threads.nil?

      remaining_threads = unresolved_threads.reject do |thread|
        superseded_paid_agent_thread?(thread, clean_review:, current_head_sha:)
      end
      bot_thread_triggers = review_bot_thread_triggers(remaining_threads, allowed_bot_logins:)
      return [] if bot_thread_triggers.empty?

      [
        { type: "review_bot_review_pending", details: "A review bot still has unresolved feedback" },
        *bot_thread_triggers
      ]
    end

    def superseded_paid_agent_thread?(thread, clean_review:, current_head_sha:)
      return false unless paid_agent_clean_review?(clean_review)
      return false unless clean_review[:commit_id] == current_head_sha

      comments = Array(thread[:comments])
      comments.any? && comments.all? do |comment|
        RunnerSupport.runner_bot_username_for?("paid_agent", comment[:author])
      end
    end

    def log_signal_error(signal, project, issue, error)
      logger.warn(
        message: "pr_scanner.signal_check_failed",
        signal: signal,
        project_id: project.id,
        pr_number: issue.github_number,
        error: error.message
      )
    end

    # --- Auto-merge strategy delegation ---

    # Paired result of a single auto-merge analysis: the collected signals
    # and the strategy's evaluation of them, so callers can reuse both
    # without re-running the signal gates.
    AutoMergeEvaluation = Data.define(:signals, :analysis)
    AutoMergeSignalBuild = Data.define(:signals, :review_freshness, :approval_evidence)

    # Evaluates human-authored PR merge eligibility via the AutoMerge
    # strategy. Collects signals from provider data, persists the blocker
    # snapshot, and delegates the decision to {Automation::Strategies::AutoMerge}.
    # @spec AUTO-MERGE-005
    def auto_merge_eligible?(project, client, issue, pr_data:, checks:, reviews:, unresolved_threads: nil,
      progress_state: nil)
      evaluation = analyze_auto_merge(project, client, issue,
        pr_data: pr_data, checks: checks, reviews: reviews, unresolved_threads: unresolved_threads,
        progress_state: progress_state)
      auto_merge_active?(project, issue) && evaluation&.analysis&.eligible? || false
    end

    # Runs the full auto-merge analysis once and returns the
    # {AutoMergeEvaluation} (signals + analysis), or nil when PR data is
    # missing. The assessment is persisted for manual-merge projects too, but
    # callers must still check `auto_merge_active?` before acting on
    # eligibility. Callers that need both the eligibility decision and the
    # underlying signals must use this instead of calling
    # auto_merge_eligible? followed by build_auto_merge_signals, which would
    # evaluate the expensive GitHub gates twice.
    def analyze_auto_merge(project, client, issue, pr_data:, checks:, reviews:, unresolved_threads: nil,
      progress_state: nil)
      signal_build = build_auto_merge_signals(project, client, issue,
        pr_data: pr_data, checks: checks, reviews: reviews, unresolved_threads: unresolved_threads,
        progress_state: progress_state)
      return if signal_build.nil?

      signals = signal_build.signals

      log_skip_auto_merge(project, issue) if signals.skip_auto_merge?

      analysis = evaluate_auto_merge(project, signals)
      stage_auto_merge_snapshot(
        issue,
        analysis,
        review_freshness: signal_build.review_freshness,
        approval_evidence: signal_build.approval_evidence,
        head_sha: pr_head_sha(pr_data)
      )
      AutoMergeEvaluation.new(signals:, analysis:)
    end

    # Collects the provider-neutral auto-merge preconditions for a
    # human-authored PR into an {Automation::Strategies::AutoMerge::Signals}.
    # @spec INBOX-FOUNDATION-011 OPERATOR-INBOX-002K
    # Returns nil when PR data is missing. This policy assessment deliberately
    # runs while auto-merge is off so the Inbox can distinguish manual review
    # and merge decisions from pending machine work without render-time GitHub
    # calls; it does not itself authorize automatic execution.
    def build_auto_merge_signals(project, client, issue, pr_data:, checks:, reviews:, unresolved_threads: nil,
      progress_state: nil)
      return nil unless pr_data.present? && (auto_merge_active?(project, issue) || project.auto_merge_mode == "off")

      owner_approved = owner_approved_or_self_authored?(project, reviews, pr_data)
      checks_green = !checks.nil? && all_checks_green?(checks)
      mergeable = pr_data[:mergeable] == true
      review_feedback_clear = no_outstanding_review_feedback?(
        project, client, issue, reviews, checks: checks, pr_data: pr_data,
        unresolved_threads: unresolved_threads
      )
      blocking_reviews_complete = all_blocking_review_methods_complete?(
        project, issue, reviews, checks: checks, pr_data: pr_data, progress_state: progress_state
      )
      review_freshness_result = freshness_for_head(client, project, issue, pr_data, reviews)
      review_freshness = review_freshness_result.state
      stale_approvals = review_freshness_result.stale_approvals
      reviews_fresh = review_freshness == :fresh
      dependencies_resolved = if human_dependency_check_required?(
        owner_approved: owner_approved,
        checks_green: checks_green,
        mergeable: mergeable,
        review_feedback_clear: review_feedback_clear,
        blocking_reviews_complete: blocking_reviews_complete
      )
        dependencies_resolved?(client, project, issue)
      else
        false
      end

      skip_label = issue.auto_merge_skipped?
      hold_for_review = issue.held_for_review?
      # @spec INTENT-CONFORMANCE-007
      intent_conformance_ok = IntentConformance::Signal.ok?(
        project: project, issue: issue, head_sha: pr_head_sha(pr_data)
      )
      conflict_repair_scope_ok = PullRequests::ConflictRepairScopeGate.call(
        project:, issue:, head_sha: pr_head_sha(pr_data), integration_base_sha: pr_base_sha(pr_data)
      ).allowed?

      signals = Automation::Strategies::AutoMerge::Signals.build(
        issue_id: issue.id,
        pr_number: issue.github_number,
        owner_approved: owner_approved,
        checks_green: checks_green,
        mergeable: mergeable,
        review_feedback_clear: review_feedback_clear,
        blocking_reviews_complete: blocking_reviews_complete,
        reviews_fresh: reviews_fresh,
        dependencies_resolved: dependencies_resolved,
        skip_auto_merge: skip_label,
        hold_for_review: hold_for_review,
        intent_conformance_ok: intent_conformance_ok,
        technical_merge_clear: !PullRequests::TechnicalMergeBlockers.blocked?(issue),
        conflict_repair_scope_ok: conflict_repair_scope_ok
      )

      AutoMergeSignalBuild.new(
        signals:,
        review_freshness:,
        approval_evidence: approval_evidence_for(project, reviews, pr_data, stale_approvals: stale_approvals)
      )
    end

    # Evaluates bot-authored PR merge eligibility via the AutoMerge
    # strategy. Bot PRs skip owner-approval and review-feedback gates.
    # @spec AUTO-MERGE-005
    def auto_merge_eligible_bot?(project, client, issue, checks:, mergeable:, head_sha: nil, integration_base_sha: nil)
      dependabot_eligible = project.auto_merge_dependabot?
      merge_executor_supported = supported_dependency_update_merge_author?(issue.github_creator_login)
      checks_green = !checks.nil? && checks.any? && all_checks_green?(checks)
      mergeable_signal = mergeable == true
      dependencies_resolved = if bot_dependency_check_required?(
        dependabot_eligible: dependabot_eligible,
        merge_executor_supported: merge_executor_supported,
        checks_green: checks_green,
        mergeable: mergeable_signal
      )
        dependencies_resolved?(client, project, issue)
      else
        false
      end

      skip_label = issue.auto_merge_skipped?
      hold_for_review = issue.held_for_review?
      conflict_repair_scope_ok = PullRequests::ConflictRepairScopeGate.call(
        project:, issue:, head_sha:, integration_base_sha:
      ).allowed?

      signals = Automation::Strategies::AutoMerge::Signals.build(
        issue_id: issue.id,
        pr_number: issue.github_number,
        bot_authored: true,
        dependabot_eligible: dependabot_eligible,
        merge_executor_supported: merge_executor_supported,
        checks_green: checks_green,
        mergeable: mergeable_signal,
        dependencies_resolved: dependencies_resolved,
        skip_auto_merge: skip_label,
        hold_for_review: hold_for_review,
        conflict_repair_scope_ok: conflict_repair_scope_ok,
        technical_merge_clear: !PullRequests::TechnicalMergeBlockers.blocked?(issue)
      )

      log_skip_auto_merge(project, issue) if skip_label

      analysis = evaluate_auto_merge(project, signals)
      stage_auto_merge_snapshot(issue, analysis)
      analysis.eligible?
    end

    # Deliberately excludes `reviews_fresh`: the owner-approval-stale trigger
    # (@spec AUTO-MERGE-007) needs to know whether dependencies are truly
    # resolved even when staleness is the only other blocker, so it can tell
    # a PR that is genuinely otherwise-green from one where dependencies were
    # never checked. See `stale_approval_only_blocker?`.
    def human_dependency_check_required?(owner_approved:, checks_green:, mergeable:,
      review_feedback_clear:, blocking_reviews_complete:)
      owner_approved &&
        checks_green &&
        mergeable &&
        review_feedback_clear &&
        blocking_reviews_complete
    end

    def bot_dependency_check_required?(dependabot_eligible:, merge_executor_supported:, checks_green:, mergeable:)
      dependabot_eligible &&
        merge_executor_supported &&
        checks_green &&
        mergeable
    end

    def all_blocking_review_methods_complete?(project, issue, reviews, checks:, pr_data:, progress_state:)
      Reviews::BlockingMethodsComplete.call(
        project: project, issue: issue, reviews: reviews, checks: checks, pr_data: pr_data,
        progress_state: progress_state
      )
    end

    def supported_dependency_update_merge_author?(login)
      return false if login.blank?

      DependabotAutoMergeJob::DEPENDABOT_AUTHORS.include?(login.downcase)
    end

    # Delegates to the shared PullRequests::DependenciesResolved so the
    # scan and the awaiting_approval escalation re-validation
    # (PullRequests::BlockedOnlyOnApproval) apply the same dependency
    # gate.
    def dependencies_resolved?(client, project, issue)
      PullRequests::DependenciesResolved.call(
        collector: pull_request_collector(project, client:),
        project: project,
        issue: issue,
        logger: logger
      )
    end

    # @spec AUTO-MERGE-008 — a trusted PR activation label (paid-auto-merge)
    # enables auto-merge for that pull request even when the project-level
    # setting is off.
    def auto_merge_active?(project, issue)
      Automation::FeatureActivation.human_pull_request_auto_merge_enabled?(project:, pull_request: issue)
    end

    def evaluate_auto_merge(project, signals)
      Automation::Strategies::Select.call(strategy_type: :auto_merge, project: project)
        .analyze(signals, owner_reviewer_login: project.owner_reviewer_login)
    end

    def pull_request_collector(project, client: nil)
      @pull_request_collectors ||= {}
      @pull_request_collectors[project.id] ||= Automation::Signals::PullRequestCollector.new(
        providers: Automation::Signals::ProviderContext.for(project, client: client || project.client),
        client: client || project.client,
        logger: logger
      )
    end

    def log_triggers(project, issue, triggers)
      logger.info(
        message: "pr_scanner.triggers_detected",
        project_id: project.id,
        pr_number: issue.github_number,
        triggers: triggers.map { |t| t[:type] }
      )
    end

    # @spec TEMPORAL-ORCHESTRATION-025 INBOX-PROGRESS-002
    def persist_page_scan_metadata(issues, scanned_at, actionable_issue_ids:)
      accounts = Issue.transaction do
        issues.filter_map do |issue|
          persist_scan_metadata(issue, scanned_at, acknowledge: !actionable_issue_ids.include?(issue.id))
        end.uniq
      end
      accounts.each { |account| invalidate_inbox_cache(account) }
    end

    def invalidate_inbox_cache(account)
      Dashboard::CacheVersion.bump(account, scope: Dashboard::CacheVersion::INBOX_SCOPE)
    rescue StandardError => error
      logger.warn(
        message: "pr_scanner.inbox_cache_invalidation_failed",
        account_id: account.id,
        error: error.message
      )
    end

    def persist_scan_metadata(issue, scanned_at, acknowledge:)
      # `scan_merge_conflict_only` calls this for a PR that was eligible for a
      # rescan but never reached `stage_auto_merge_snapshot`. Without this
      # guard the persisted snapshot from the previous full scan would be wiped
      # to nil — AutoMergeStatus would then report `diagnostics_unavailable`
      # until the next full scan, even when a valid blocker (e.g. stale
      # approval) had just been recorded (#3653).
      staged_this_pass = auto_merge_snapshots.key?(issue.id)
      snapshot = auto_merge_snapshots.delete(issue.id)
      snapshot_head_sha = auto_merge_head_shas.delete(issue.id)
      current_head_sha = live_pr_states.dig(issue.id, :head_sha)
      approval_evidence = auto_merge_approval_evidences.delete(issue.id) || {}

      attributes = acknowledge ? { last_pr_scan_at: scanned_at } : {}
      if staged_this_pass
        previous_snapshot = issue.auto_merge_blockers
        assessment_head_sha = snapshot_head_sha || current_head_sha
        attributes[:auto_merge_blockers] = snapshot
        attributes[:auto_merge_evaluated_at] = snapshot.present? ? scanned_at : nil
        attributes[:auto_merge_head_sha] = snapshot.present? ? assessment_head_sha : nil
        current_head_sha ||= assessment_head_sha
      end
      # Draft scans do not stage an auto-merge assessment, but their observed
      # head is still the authoritative revision for a local TDD verdict.
      attributes[:last_scanned_head_sha] = current_head_sha if current_head_sha.present?
      issue.update_columns(attributes) if attributes.any?
      if staged_this_pass
        Inbox::MergeAssessmentHistoryRecorder.call(
          issue:, previous_snapshot:, snapshot:, scanned_at:, head_sha: assessment_head_sha, approval_evidence:
        )
      end
      issue.project.account if staged_this_pass
    end

    def auto_merge_snapshots
      @auto_merge_snapshots ||= {}
    end

    def check_run_results
      @check_run_results ||= {}
    end

    def observed_reviews
      @observed_reviews ||= {}
    end

    def auto_merge_head_shas
      @auto_merge_head_shas ||= {}
    end

    def auto_merge_approval_evidences
      @auto_merge_approval_evidences ||= {}
    end

    def stage_auto_merge_snapshot(issue, analysis, review_freshness: :fresh, approval_evidence: {}, head_sha: nil)
      snapshot = {
        "failed" => analysis.failed_blockers.map(&:to_h).map(&:stringify_keys),
        "not_evaluated" => analysis.not_evaluated_blockers.map(&:to_h).map(&:stringify_keys)
      }

      remap_review_freshness_failure!(snapshot) if review_freshness == :not_evaluated
      attach_stale_approval_evidence!(snapshot, approval_evidence) if approval_evidence.present?

      auto_merge_snapshots[issue.id] = snapshot
      auto_merge_head_shas[issue.id] = head_sha if head_sha.present?
      auto_merge_approval_evidences[issue.id] = approval_evidence.fetch("owner_approval", {})
    end

    # Persist revision evidence for each blocking approval that actually
    # failed freshness, so the Inbox explanation matches the policy
    # decision. Inbox renderers must not make a fresh GitHub call merely to
    # explain why an approval GitHub still displays is no longer fresh for
    # Paid's policy; when the manual review method is enabled, a fresh
    # owner re-approval can coexist with a stale configured manual reviewer
    # approval, and showing only the owner's SHA/time would mis-attribute
    # the staleness (#4519).
    # @spec OPERATOR-INBOX-002K
    def approval_evidence_for(project, reviews, pr_data, stale_approvals: [])
      current_revision = pr_head_sha(pr_data)
      entries = stale_approvals.map do |approval|
        {
          "approver_login" => approval[:user_login],
          "approved_revision" => approval[:commit_id],
          "approved_at" => approval[:submitted_at]&.iso8601,
          "current_revision" => current_revision
        }.compact
      end
      evidence = { "owner_approval" => owner_approval_evidence(project, reviews, current_revision) }.compact
      evidence["stale_approvals"] = entries if entries.any?
      evidence
    end

    def owner_approval_evidence(project, reviews, current_revision)
      approval = Reviews::OwnerApproval.latest_approval(project:, reviews:)
      return unless approval

      {
        "approver_login" => approval[:user_login],
        "approved_revision" => approval[:commit_id],
        "approved_at" => approval[:submitted_at]&.iso8601
      }.compact
    end

    def attach_stale_approval_evidence!(snapshot, approval_evidence)
      blocker = Array(snapshot["failed"]).find { |candidate| candidate["signal"] == "reviews_fresh" }
      stale_evidence = approval_evidence.slice("stale_approvals")
      blocker["approval_evidence"] = stale_evidence if blocker && stale_evidence.present?
    end

    def remap_review_freshness_failure!(snapshot)
      failed = Array(snapshot["failed"])
      review_freshness_blocker = failed.find { |blocker| blocker["signal"] == "reviews_fresh" }
      return unless review_freshness_blocker

      snapshot["failed"] = failed.reject { |blocker| blocker["signal"] == "reviews_fresh" }
      snapshot["not_evaluated"] = Array(snapshot["not_evaluated"]) + [
        review_freshness_blocker.merge(
          "status" => "not_evaluated",
          "reason_code" => "review_freshness_not_evaluated",
          "sanitized_message" => "Review freshness could not be evaluated for the current HEAD commit.",
          "next_action" => "Resolve the freshness-classification error, then let Paid re-evaluate auto-merge eligibility."
        )
      ]
    end

    def log_skip_auto_merge(project, issue)
      logger.info(
        message: "pr_scanner.auto_merge_skipped_by_label",
        project_id: project.id,
        pr_number: issue.github_number,
        label: Automation::Strategies::AutoMerge::SKIP_AUTO_MERGE_LABEL
      )
    end
  end
end
