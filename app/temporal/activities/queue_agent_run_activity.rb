# frozen_string_literal: true

module Activities
  class QueueAgentRunActivity < BaseActivity
    activity_name "QueueAgentRun"
    GOALS_REQUIRING_TRUSTED_ISSUE = %w[create_pr].freeze

    # @spec TEMPORAL-ORCHESTRATION-022 FOCUSED-RUN-023 AUTO-MERGE-026
    def execute(input)
      project_id = input[:project_id]
      issue_id = input[:issue_id]
      custom_prompt = input[:custom_prompt]
      requested_agent_type = input[:agent_type]
      provider_id = input[:runner_id]
      source_pull_request_number = input[:source_pull_request_number]
      tdd_phase = input[:tdd_phase]
      goal = input[:goal]
      focus = input[:focus] || "general"
      trigger_type = input[:trigger_type]
      automatic_authorization = trigger_type.nil? || trigger_type == "automatic"
      auto_pick = input.fetch(:auto_pick, false)
      count_toward_draft_review_round = input.fetch(:count_toward_draft_review_round, false)
      expected_draft_review_count = input[:expected_draft_review_count]
      action_evidence = normalized_action_evidence(input[:action_evidence])
      tdd_review_purpose = input[:tdd_review_purpose]
      ci_validation_context = input[:ci_validation_context].deep_stringify_keys if input[:ci_validation_context].is_a?(Hash)
      focus_evidence = input[:focus_evidence].is_a?(Hash) ? input[:focus_evidence].deep_stringify_keys : {}
      technical_followup_requested = focus_evidence.key?(PullRequests::TechnicalMergeBlockers::FOLLOWUP_METADATA_KEY)
      technical_followup = focus_evidence[PullRequests::TechnicalMergeBlockers::FOLLOWUP_METADATA_KEY]
      review_recovery_key = ReviewThreads::FollowupAssessment::RECOVERY_KEY
      review_recovery = focus_evidence[review_recovery_key]

      activity_info = Temporalio::Activity::Context.current_or_nil&.info
      admission_key = pr_admission_key(activity_info) if automatic_authorization && source_pull_request_number.present?
      project = Project.find(project_id)
      goal ||= project.account.tenant_setting&.default_goal || "create_pr"
      if trigger_type.nil? && goal == "create_pr" && source_pull_request_number.present?
        trigger_type = AgentRun.retry_trigger_type_for(
          project: project,
          source_pull_request_number: source_pull_request_number,
          goal: goal
        )
      end
      trigger_type ||= "automatic"
      issue = issue_id ? Issue.find(issue_id) : nil
      if issue && issue.project_id != project.id
        return { queued: false, skipped: true, reason: "issue_project_mismatch" }
      end

      phase_rollout_observed = automatic_authorization && Automation::RolloutGuard.enabled?(project)

      # PR follow-up runs (source_pull_request_number present) intentionally do
      # not reuse the issue-trust gate below. They are authorized upstream by
      # Automation::PullRequestScanPolicy#authorized_for_automation_scan?
      # (trusted authors, dependency-update bots, or trusted-user-added labels)
      # or by LabelPolicy#authorized_for_trigger?. BuildForPr still filters
      # comment bodies independently, so this bypass only affects run creation.
      pr_followup_run = source_pull_request_number.present?
      if issue_requires_trust?(goal) && issue&.untrusted? && !pr_followup_run
        logger.info(
          message: "queue_agent_run.untrusted_issue_skipped",
          project_id: project.id,
          issue_id: issue.id,
          github_creator_login: issue.github_creator_login,
          goal: goal
        )
        return { queued: false, skipped: true, reason: "untrusted_issue" }
      end

      # Delegated-work boundary recheck: an admitted bounded authorization
      # that has since been revoked, gone stale, or blown its budget must not
      # queue new delegated work. The boundary caller names itself via
      # :delegated_boundary (queue by default, follow_up from the follow-up
      # scheduler); a block routes to one focused Inbox decision.
      # @spec PROJECT-DELEGATION-004 @spec BOUNDED-PHASE-AUTHORIZATION-004
      # @spec BOUNDED-PHASE-AUTHORIZATION-006
      delegated_recheck = Automation::DelegatedActionAdmission.call(
        project: project,
        issue: issue,
        pull_request_number: source_pull_request_number,
        goal: goal,
        action_evidence: action_evidence,
        boundary: input.fetch(:delegated_boundary, "queue").to_sym,
        trigger: trigger_type
      )
      if delegated_recheck&.blocked?
        logger.info(
          message: "queue_agent_run.delegated_boundary_blocked",
          project_id: project.id,
          issue_id: issue&.id,
          pull_request_number: source_pull_request_number,
          goal: goal,
          boundary: delegated_recheck.boundary,
          reasons: delegated_recheck.reasons.map(&:to_s)
        )
        return { queued: false, skipped: true, reason: "delegated_boundary_blocked" }
      end

      respect_requested = input.key?(:agent_type) || input.key?(:runner_id)
      if technical_followup_requested
        unless goal == "create_pr" && issue&.project_id == project.id && issue.github_number == source_pull_request_number
          return { queued: false, skipped: true, reason: "technical_blocker_changed" }
        end
        technical_head = technical_followup_head(issue)
        return { queued: false, skipped: true, reason: "technical_blocker_unavailable" } unless technical_head
      end
      provider_id, agent_type = resolve_runner_selection(
        project: project,
        requested_agent_type: requested_agent_type,
        requested_runner_id: provider_id,
        goal: goal,
        agent_type_provided: input.key?(:agent_type),
        runner_id_provided: input.key?(:runner_id)
      )

      # Use a transaction with row-level locking to prevent duplicate
      # queued/active runs for the same issue or PR under concurrency.
      # Falls back to DB unique indexes (RecordNotUnique) as a safety net
      # for races between concurrent activity executions.
      # @spec TEMPORAL-ORCHESTRATION-012 AUTOMATION-PHASES-014 MANUAL-RUN-RETRY-010
      agent_run, duplicate, enhancement_limit_reached, enhancement_held, phase_block_reason = begin
        with_phase_rollout_lock(project, phase_rollout_observed) do
          AgentRun.transaction(requires_new: true) do
          project.lock! if automatic_authorization
          issue.lock! if issue
          if automatic_authorization && goal == "create_pr" && issue && !issue.is_pull_request? && !pr_followup_run
            hold = issue.auto_pick_create_pr_admission_hold
            if hold && !hold.recoverable_rate_limited?
              AgentRuns::AdmissionInbox.preserved_work(hold)
              return { queued: false, skipped: true, reason: "implementation_work_produced" }
            end
          end
          if technical_followup_requested &&
              (!PullRequests::TechnicalMergeBlockers.followup_current?(issue:, evidence: technical_followup, head_sha: technical_head) ||
                PullRequests::TechnicalMergeBlockers.followup_attempted?(issue, technical_followup))
            return { queued: false, skipped: true, reason: "technical_blocker_changed" }
          end
          prior = find_prior_pr_admission(project, source_pull_request_number, goal, admission_key) if admission_key && activity_info.attempt > 1
          if prior
            [ prior, true, false, false, nil ]
          elsif focus_evidence.key?(review_recovery_key) &&
              !(automatic_authorization && goal == "create_pr" && focus == "review_feedback" &&
                review_recovery_available?(issue, source_pull_request_number, review_recovery))
            return { queued: false, skipped: true, reason: "review_feedback_recovery_unavailable" }
          elsif automatic_enhancement_held?(project, issue, goal, trigger_type)
            [ nil, false, false, true, nil ]
          elsif (existing = find_existing_run(project, issue, source_pull_request_number))
            [ existing, true, false, false, nil ]
          elsif automatic_authorization && goal == "review" && input.key?(:ci_validation_context) &&
              !(issue&.is_pull_request? && issue.project_id == project.id && issue.github_number == source_pull_request_number &&
                Reviews::CurrentHeadCiRecovery.valid_context?(context: ci_validation_context, head_sha: issue.last_scanned_head_sha))
            return { queued: false, skipped: true, reason: "ci_validation_context_changed" }
          elsif automatic_authorization && goal == "review" && source_pull_request_number.present? && ci_validation_context.present? &&
              Reviews::CurrentHeadCiRecovery.claimed?(project:, pr_number: source_pull_request_number, context: ci_validation_context)
            return { queued: false, skipped: true, reason: "ci_validation_already_claimed" }
          elsif enhancement_round_limit_reached?(project, issue, goal, trigger_type)
            [ nil, false, true, false, nil ]
          else
            if automatic_authorization && goal == "create_pr" && issue&.is_pull_request? &&
                issue.github_number == source_pull_request_number
              evidence_head = focus_evidence["ci_repair_head_sha"]
              if focus == "ci_fix" && evidence_head.present? && evidence_head != issue.last_scanned_head_sha
                return { queued: false, skipped: true, reason: "ci_repair_head_changed" }
              end
              parked = PullRequests::RepeatedRepairFailure.call(issue:, head_sha: issue.last_scanned_head_sha, focus:,
                ci_evidence: focus_evidence[Ci::RepairEvidence::KEY])
              return { queued: false, skipped: true, reason: "repeated_repair_failure" } if parked
            end
            run = AgentRun.new(
              project: project,
              issue: issue,
              initiating_user_id: input[:initiating_user_id],
              provider_id: provider_id,
              agent_type: agent_type,
              custom_prompt: custom_prompt,
              source_pull_request_number: source_pull_request_number,
              goal: goal,
              focus: focus,
              tdd_phase: tdd_phase,
              trigger_type: trigger_type,
              # A PR repair may inherit manual queue priority, but its
              # authorization still comes from the automatic workflow.
              external_metadata: run_external_metadata(
                automatic_authorization: automatic_authorization,
                action_evidence: action_evidence,
                tdd_review_purpose: tdd_review_purpose,
                technical_followup: technical_followup,
                goal: goal,
                source_pull_request_number: source_pull_request_number,
                tdd_approval: focus_evidence["tdd_approval"],
                ci_validation_context: ci_validation_context
              ).merge(pr_admission_metadata(issue, source_pull_request_number, admission_key))
                .merge({ review_recovery_key => review_recovery }.compact)
                .merge(focus == "ci_fix" ? focus_evidence.slice(Ci::RepairEvidence::KEY, "ci_repair_head_sha",
                  "ci_repair_check_runs", "ci_repair_verification_command") : {}),
              auto_pick: auto_pick,
              count_toward_draft_review_round: count_toward_draft_review_round,
              expected_draft_review_count: expected_draft_review_count,
              # @spec REVIEW-DEPTH-006 — snapshot the project's effective
              # review_depth preset at queue time so later project changes
              # cannot retroactively alter the run's review behavior.
              review_depth_snapshot: project.effective_review_depth,
              status: "queued"
            )
            reason = automatic_phase_block_reason(run, phase_rollout_observed)
            if reason
              [ nil, false, false, false, reason ]
            elsif !schema_ready?(project)
              return { queued: false, skipped: true, reason: "schema_not_ready" }
            else
              consume_enhancement_round!(issue) if automatic_enhancement?(goal, trigger_type, issue)
              run.save!
              snapshot_page_load_evidence!(run, input[:focus_evidence])
              snapshot_tdd_review_feedback!(run, input[:tdd_review_feedback])
              [ run, false, false, false, nil ]
            end
          end
          end
        end
      rescue ActiveRecord::RecordNotUnique
        existing = find_existing_run(project, issue, source_pull_request_number)
        raise unless existing

        # Runs outside the rolled-back transaction without a row lock. If two
        # concurrent RecordNotUnique rescues race here, the idempotency guard in
        # merge_draft_review_round_tracking! prevents double-writes. Both callers
        # originate from the same poll cycle so they pass identical values; the
        # last writer wins harmlessly.
        [ existing, true, false, false, nil ]
      end

      if phase_block_reason
        logger.info(
          message: "queue_agent_run.phase_authorization_blocked",
          project_id: project.id,
          issue_id: issue&.id,
          goal: goal,
          reason: phase_block_reason
        )
        return { queued: false, skipped: true, reason: phase_block_reason }
      end

      if enhancement_held
        logger.info(
          message: "queue_agent_run.automatic_enhancement_held",
          project_id: project.id,
          issue_id: issue.id,
          issue_number: issue.github_number
        )
        return { queued: false, skipped: true, reason: "effective_skip_label_hold" }
      end

      if enhancement_limit_reached
        stop_for_enhancement_limit(project, issue)
        return { queued: false, skipped: true, reason: "enhancement_round_limit" }
      end

      if duplicate
        if agent_run.goal == goal
          merge_draft_review_round_tracking!(agent_run,
            count_toward_draft_review_round: count_toward_draft_review_round,
            expected_draft_review_count: expected_draft_review_count)
        end

        logger.info(
          message: "concurrency.duplicate_run_skipped",
          agent_run_id: agent_run.id,
          project_id: project_id,
          issue_id: issue_id,
          requested_goal: goal,
          existing_goal: agent_run.goal,
          cross_goal: agent_run.goal != goal
        )
        ProcessRunQueueJob.perform_later if agent_run.queued?
        return { agent_run_id: agent_run.id, queued: false, duplicate: true,
                 cross_goal: agent_run.goal != goal,
                 same_admission: admission_key.present? && agent_run.external_metadata["pr_queue_admission"] == admission_key }
      end

      AgentRuns::RunnerSelectionLogger.call(
        project: project,
        issue: issue,
        agent_run: agent_run,
        goal: goal,
        requested_agent_type: requested_agent_type,
        requested_runner_id: input[:runner_id],
        respect_requested: respect_requested,
        resolved_runner_id: provider_id,
        resolved_agent_type: agent_type
      ) if respect_requested

      logger.info(
        message: "concurrency.agent_run_queued",
        agent_run_id: agent_run.id,
        project_id: project_id,
        issue_id: issue_id
      )

      ProcessRunQueueJob.perform_later

      { agent_run_id: agent_run.id, queued: true }
    end

    private

    # @spec TEMPORAL-ORCHESTRATION-022
    def schema_ready?(project)
      # Keep the admission connection and its tenant transaction in place.
      ActiveRecord::Migration.check_pending_migrations
      true
    rescue ActiveRecord::PendingMigrationError => error
      logger.error(
        message: "queue_agent_run.schema_not_ready",
        project_id: project.id,
        error_class: error.class.name,
        error: error.message
      )
      false
    end

    def pr_admission_key(info)
      return unless info&.workflow_run_id.present?

      "#{info.workflow_run_id}:#{info.activity_id}"
    end

    def find_prior_pr_admission(project, number, goal, admission_key)
      project.agent_runs.where(source_pull_request_number: number, goal:)
        .where("external_metadata ->> 'pr_queue_admission' = ?", admission_key).first
    end

    def pr_admission_metadata(issue, number, admission_key)
      metadata = { "pr_queue_admission" => admission_key }.compact
      if issue&.is_pull_request? && issue.github_number == number && issue.last_scanned_head_sha.present?
        metadata[PullRequests::RepeatedRepairFailure::HEAD_KEY] = issue.last_scanned_head_sha
      end
      metadata
    end

    # @spec FOCUSED-RUN-014
    def review_recovery_available?(issue, number, evidence)
      return false unless issue&.is_pull_request? && issue.github_number == number && evidence.is_a?(Hash)
      return false unless issue.last_scanned_head_sha.present? && evidence["head_sha"] == issue.last_scanned_head_sha

      runs = AgentRun.pr_history_scope(project: issue.project, issue:, pr_number: number)
      source = runs.find_by(id: evidence["source_run_id"], source_pull_request_number: number)
      source && ReviewThreads::FollowupAssessment.recovery_evidence(source) == evidence &&
        !ReviewThreads::FollowupAssessment.recovery_attempted?(runs, evidence)
    end

    # @spec AUTO-MERGE-012
    def technical_followup_head(issue)
      PullRequests::TechnicalMergeBlockers.followup_head(issue)
    rescue Automation::Providers::RepositoryProvider::ProviderError, GithubClient::AuthenticationError => error
      level = error.is_a?(GithubClient::AuthenticationError) ? :error : :warn
      logger.public_send(level, message: "queue_agent_run.technical_followup_deferred",
        project_id: issue.project_id, issue_id: issue.id, error_class: error.class.name)
      nil
    end

    def normalized_action_evidence(evidence)
      evidence.is_a?(Hash) ? evidence.stringify_keys : {}
    end

    def run_external_metadata(automatic_authorization:, action_evidence:, tdd_review_purpose:, technical_followup:, goal:,
      source_pull_request_number:, tdd_approval:, ci_validation_context:)
      metadata = automatic_authorization ? { "automatic_authorization" => true } : {}
      metadata["action_evidence"] = action_evidence if action_evidence.present?
      metadata["tdd_review_purpose"] = tdd_review_purpose if tdd_review_purpose.present?
      metadata[PullRequests::TechnicalMergeBlockers::FOLLOWUP_METADATA_KEY] = technical_followup if technical_followup.present?
      # @spec TDD-PR-009
      metadata["tdd_approval"] = tdd_approval if goal == "create_pr" && source_pull_request_number.present? && tdd_approval.is_a?(Hash)
      metadata[Reviews::CurrentHeadCiRecovery::METADATA_KEY] = ci_validation_context if goal == "review" && ci_validation_context.is_a?(Hash)
      metadata
    end

    def with_phase_rollout_lock(project, phase_rollout_observed)
      return yield unless phase_rollout_observed

      Automation::Phases::RollbackProtection.with_project_lock(project) { yield }
    end

    def automatic_phase_block_reason(run, phase_rollout_observed)
      if phase_rollout_observed && !Automation::RolloutGuard.enabled?(run.project)
        return "phase_rollout_changed"
      end

      policy = AgentRuns::RecheckIssueEligibility.withdrawn_phase_policy(run)
      "phase_policy_denied" if policy
    end

    def automatic_enhancement?(goal, trigger_type, issue)
      issue.present? && goal == "enhance_issue" && trigger_type == "automatic"
    end

    # @spec ISSUE-ENHANCEMENT-018 LABEL-CONTROL-008
    def automatic_enhancement_held?(project, issue, goal, trigger_type)
      return false unless automatic_enhancement?(goal, trigger_type, issue)

      Automation::Strategies::AutoPick::DefaultCandidateSource
        .effective_skip_label_hold?(project, issue.id)
    end

    def enhancement_round_limit_reached?(project, issue, goal, trigger_type)
      automatic_enhancement?(goal, trigger_type, issue) &&
        issue.enhance_issue_rounds >= project.max_enhance_issue_reevaluation_rounds
    end

    # @spec ISSUE-ENHANCEMENT-011
    def consume_enhancement_round!(issue)
      issue.update!(enhance_issue_rounds: issue.enhance_issue_rounds + 1)
    end

    def stop_for_enhancement_limit(project, issue)
      IssueEnhancements::StopForManualReview.call(
        project: project,
        issue: issue,
        reason: "Paid reached the configured enhancement-round limit."
      )
    end

    def resolve_runner_selection(project:, requested_agent_type:, requested_runner_id:, goal:, agent_type_provided:, runner_id_provided:)
      unless runner_id_provided || agent_type_provided
        # Preserve the configured family for queue displays without consuming
        # round-robin state or committing a candidate before dispatch.
        owner = project.effective_owner
        identifier = owner&.settings&.default_runner_identifier_for_goal(goal)
        key = Runner.for_identifier(owner, identifier)&.runner_key if identifier.present?
        family = project.model_preferences["preferred_agent_type"].presence || Runner.agent_type_for(key || Runner.default_runner_key)
        return [ nil, family ]
      end

      AgentRuns::RunnerResolver.call(
        project: project,
        goal: goal,
        requested_agent_type: requested_agent_type,
        requested_runner_id: requested_runner_id,
        respect_requested: runner_id_provided || agent_type_provided,
        logger: logger
      )
    end

    # A performance follow-up run carries the regression it was queued for. The
    # snapshot is taken once, at creation, so a later capture that updates the
    # finding cannot change what this run was asked to fix. The evidence the
    # scanner threads through carries the finding's id, so the attempt
    # accounting lands on the exact finding that selected the run even when a
    # later capture resolved it and reopened the same route as a new row.
    # @spec PAGE-LOAD-FOLLOWUP-004
    def snapshot_page_load_evidence!(run, provided_evidence)
      return unless run.focus == "performance_regression"

      finding = find_page_load_finding(run, provided_evidence)
      evidence = provided_evidence.presence || finding&.evidence
      return if evidence.blank?

      # @spec PAGE-LOAD-FOLLOWUP-006
      finding&.record_followup_attempt!

      metadata = run.external_metadata.is_a?(Hash) ? run.external_metadata.deep_dup : {}
      metadata["page_load_regression"] = evidence.deep_stringify_keys
      run.update_columns(external_metadata: metadata)
    end

    # @spec TDD-PR-007
    def snapshot_tdd_review_feedback!(run, feedback)
      return unless run.tdd_test_writing_phase?
      return if feedback.blank?

      metadata = run.external_metadata.is_a?(Hash) ? run.external_metadata.deep_dup : {}
      metadata["tdd_review_feedback"] = feedback.deep_stringify_keys
      run.update_columns(external_metadata: metadata)
    end

    def find_page_load_finding(run, evidence)
      scope = PageLoadRegressionFinding
        .where(project_id: run.project_id, pull_request_number: run.source_pull_request_number)

      # The id is immutable and deliberately ignores status: a finding that
      # resolved between trigger and queue still owns the attempt this run
      # spends on it. Re-selecting by route would debit a reopened finding for
      # a run it never asked for.
      finding_id = finding_id_from_evidence(evidence)
      return scope.find_by(id: finding_id) if finding_id

      scope = scope.open_findings.actionable
      route_name = route_name_from_evidence(evidence)
      scope = scope.where(route_name: route_name) if route_name

      scope.order(updated_at: :desc).first
    end

    # Activity input arrives through BaseActivity::InputNormalizer, which
    # deep_symbolize_keys the payload, so the evidence can come in with either
    # string keys (in-process callers, the prompt renderer) or symbol keys
    # (Temporal-serialized input). Accept either shape.
    def finding_id_from_evidence(evidence)
      return nil unless evidence.is_a?(Hash)

      evidence[:finding_id].presence || evidence["finding_id"].presence
    end

    def route_name_from_evidence(evidence)
      return nil unless evidence.is_a?(Hash)

      evidence[:route_name].presence || evidence["route_name"].presence
    end

    def issue_requires_trust?(goal)
      GOALS_REQUIRING_TRUSTED_ISSUE.include?(goal)
    end

    # Returns nil for custom-prompt-only runs (no issue or PR) intentionally:
    # custom prompts are unique by definition and cannot be meaningfully deduplicated.
    #
    # Deduplication is goal-agnostic: any unfinished — or rate_limited (parked,
    # awaiting recovery) — run for the same issue or source PR blocks queueing
    # another. A rate_limited run still holds the work slot and will re-queue,
    # so treating it as in-flight prevents re-triggering pumps (e.g. the PR
    # CI-fix scanner) from minting a duplicate every cycle. Two runs against the
    # same PR share a branch and worktree (e.g. a review and a create_pr both
    # cloned to /workspace), so allowing them to run concurrently caused
    # WorktreeConflict failures whenever the poll cycle fired both at once. The
    # poller will re-evaluate next cycle once the in-flight run finishes.
    def find_existing_run(project, issue, source_pull_request_number)
      scope = project.agent_runs.where(status: AgentRun::DEDUP_BLOCKING_STATUSES)
      # Issue admission holds the issue row already. Taking an existing run's
      # lock here would invert terminal bookkeeping's run -> issue ordering.
      # Reconcile optional draft metadata after releasing admission ownership.
      scope = scope.lock("FOR UPDATE") unless issue
      if issue
        matches = scope.where(issue: issue)
        matches = matches.or(scope.where(source_pull_request_number: source_pull_request_number)) if source_pull_request_number
        matches.first
      elsif source_pull_request_number
        scope.where(source_pull_request_number: source_pull_request_number).first
      end
    end

    def merge_draft_review_round_tracking!(agent_run, count_toward_draft_review_round:, expected_draft_review_count:)
      return unless count_toward_draft_review_round
      return if agent_run.count_toward_draft_review_round? &&
        agent_run.expected_draft_review_count.present?

      if agent_run.trigger_type != "automatic"
        logger.warn(
          message: "concurrency.draft_tracking_skipped_manual_run",
          agent_run_id: agent_run.id
        )
        return
      end

      agent_run.update!(
        count_toward_draft_review_round: true,
        expected_draft_review_count: expected_draft_review_count
      )
    end
  end
end
