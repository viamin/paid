# frozen_string_literal: true

module Workflows
  # Orchestrates the complete agent execution lifecycle:
  # 1. Create an AgentRun record
  # 2. Provision the execution environment (with empty workspace)
  # 3. Clone repo and create branch inside the execution environment
  # 4. Run the agent to make code changes
  # 5. Push the branch and create a PR (if changes were made)
  # 6. Clean up execution-environment and worktree records
  #
  # Git operations (clone, push) run inside the container, authenticated
  # via the git credential helper proxy. No git credentials touch the host.
  #
  # Started as a child workflow from GitHubPollWorkflow when an issue
  # is labeled for agent execution.
  class AgentExecutionWorkflow < BaseWorkflow
    NO_RETRY = Temporalio::RetryPolicy.new(max_attempts: 1)

    # RunAgentActivity uses a limited retry policy so Temporal can reschedule
    # the activity on a new worker when the original worker dies (detected via
    # heartbeat timeout). Application-level errors are marked non_retryable in
    # the activity itself, so only infrastructure failures (worker crash,
    # heartbeat timeout) trigger a retry.
    RUN_AGENT_RETRY_POLICY = Temporalio::RetryPolicy.new(
      max_attempts: 2,
      initial_interval: 5,
      max_interval: 5
    )

    CLEANUP_RETRY_POLICY = Temporalio::RetryPolicy.new(
      initial_interval: 2,
      max_interval: 15,
      backoff_coefficient: 2,
      max_attempts: 5
    )

    SOURCE_CLOSURE_RETRY_POLICY = Temporalio::RetryPolicy.new(
      initial_interval: 15, max_interval: 2.minutes, backoff_coefficient: 2, max_attempts: 3
    )

    # The proxy health check activity performs a single HTTP check per
    # invocation and raises a retryable error when unhealthy. Temporal
    # manages backoff/retry via this policy (5s initial → 30s cap), freeing
    # the activity worker thread between attempts. When schedule_to_close
    # expires (MAX_WAIT_SECONDS), the workflow converts the timeout to a
    # non-retryable ProxyUnavailable error.
    PROXY_HEALTH_RETRY_POLICY = Temporalio::RetryPolicy.new(
      initial_interval: Activities::CheckProxyHealthActivity::INITIAL_POLL_INTERVAL,
      max_interval: Activities::CheckProxyHealthActivity::MAX_POLL_INTERVAL,
      backoff_coefficient: Activities::CheckProxyHealthActivity::BACKOFF_MULTIPLIER,
      max_attempts: 0 # unlimited — schedule_to_close_timeout is the deadline
    )
    PROXY_HEALTH_TIMEOUT = Activities::CheckProxyHealthActivity::MAX_WAIT_SECONDS

    # Error types from activities where the agent never produced useful work
    # or the outcome is expected/recoverable — containers are cleaned up
    # immediately for these rather than retained for diagnostics.
    # @spec GITHUB-SYNC-019
    KNOWN_FAILURE_TYPES = %w[
      AllProvidersExhausted
      AgentExecutionFailed
      CodeScanningAlertResolved
      CodeScanningEvidenceUnavailable
      IssueDraftInvalid
      McpProvisioningFailed
      MissingPrompt
      MissingUser
      ContainerNotProvisioned
      ProxyUnavailable
      RateLimit
      UntrustedIssue
    ].freeze

    # Non-ApplicationError exception classes that represent expected/recoverable
    # failures and should not trigger container retention.
    KNOWN_FAILURE_CLASSES = [
      "GithubClient::RateLimitError",
      "GithubClient::AuthenticationError"
    ].freeze

    # Infrastructure failures that occur before the LLM runner is reached.
    # When detected, the run is re-queued via RequeueInfraFailureActivity
    # instead of staying permanently failed.
    PRE_RUNNER_INFRA_PATTERNS = AgentRun::PRE_RUNNER_INFRA_KEYWORDS

    # @spec TEMPORAL-ORCHESTRATION-030
    def execute(input)
      preserve_replaced_execution = false
      inherited_error = $!
      cleanup_after_outcome = Temporalio::Workflow.patched("cleanup-after-workflow-outcome-v1")
      project_id = input[:project_id]
      issue_id = input[:issue_id]
      agent_type = input[:agent_type]
      custom_prompt = input[:custom_prompt]
      source_pull_request_number = input[:source_pull_request_number]
      agent_run_id = input[:agent_run_id]
      # RDR-048 (#2947): the queue admits each run against a planned
      # container_host. The host is forwarded through the workflow input so
      # ProvisionContainerActivity can route provisioning to the right
      # backend *before* a container resource exists; the agent_run row's
      # container_host is updated only once that backend creates/claims
      # the resource.
      planned_container_host = input[:container_host].presence
      goal = input.fetch(:goal, "create_pr")
      continuation_mode = input[:continuation_mode]

      Temporalio::Workflow.logger.info(
        "AgentExecutionWorkflow started for project=#{project_id} issue=#{issue_id}"
      )

      parent_workflow_id = input[:parent_workflow_id]

      # Step 1: Create agent run record (or resume a queued one)
      # Pass the workflow ID so newly-created runs store the real Temporal
      # workflow ID rather than CLAIMED_SENTINEL (which is only a pre-start
      # claim marker used by the queue).
      create_input = { project_id: project_id, issue_id: issue_id, agent_type: agent_type,
        custom_prompt: custom_prompt,
        initiating_user_id: input[:initiating_user_id],
        source_pull_request_number: source_pull_request_number,
        agent_run_id: agent_run_id, goal: goal,
        focus: input[:focus],
        parent_workflow_id: parent_workflow_id,
        workflow_id: current_workflow_id,
        container_host: planned_container_host,
        count_toward_draft_review_round: input[:count_toward_draft_review_round],
        expected_draft_review_count: input[:expected_draft_review_count],
        plan_docs: input[:plan_docs] }.compact

      agent_run_result = nil

      begin
        # @spec TEMPORAL-ORCHESTRATION-010 — the startup CreateAgentRunActivity
        # call lives inside the workflow's main `begin`/`rescue` block, so a
        # rejection here (most commonly a non-retryable `IssueAwaitingInput`
        # on a stale resolved clarification state — see ISSUE-ANALYSIS-017)
        # writes a `failed` terminal status with the unwrapped application
        # error before re-raising. Before the fix, the activity lived above
        # this block, so Temporal's terminal failure left the AgentRun row
        # stuck at `running` while `StaleRunDetectorJob` repeatedly requeued
        # the same blocked work — the analyze/timeout loop observed on
        # viamin/yupyup#9 (#4196). Cancellations short-circuit the rescue
        # via `raise_if_canceled!`, so the run stays in `running` until
        # Temporal cancels it (no spurious `failed` status write).
        agent_run_result = run_activity(Activities::CreateAgentRunActivity,
          create_input, timeout: 30)

        agent_run_id = agent_run_result[:agent_run_id]
        focus = agent_run_result.fetch(:focus, "general")
        runner_attempt_count = [ agent_run_result.fetch(:runner_attempt_count, 1), 1 ].max
        agent_timeout_seconds = agent_run_result.fetch(:agent_timeout_seconds, AGENT_TIMEOUT_DEFAULT)
        issue_goal_timeout_seconds = agent_run_result.fetch(
          :issue_goal_timeout_seconds,
          Activities::RunAgentActivity::DEFAULT_ISSUE_GOAL_TIMEOUT
        )
        max_execution_seconds = agent_run_result[:max_execution_seconds]
        execution_deadline = Temporalio::Workflow.now + max_execution_seconds if goal == "maintenance" && max_execution_seconds
        audit_timeout_seconds = agent_run_result[:audit_timeout_seconds]
        tdd_phase = agent_run_result[:tdd_phase]
        runner_id = agent_run_result[:runner_id]

        if agent_run_result[:paused]
          return { success: false, paused: true, agent_run_id: agent_run_id }
        end

        # @spec TEMPORAL-ORCHESTRATION-033
        Temporalio::Workflow.deprecate_patch("agent-execution-quality-gate-v1")
        gate_result = check_quality_gate(
          project_id: project_id,
          issue_id: issue_id,
          agent_run_id: agent_run_id,
          source_pull_request_number: source_pull_request_number
        )
        unless gate_result.fetch(:allowed, true)
          mark_run_failed({ agent_run_id: agent_run_id, error: quality_gate_error(gate_result) })

          return { success: false, quality_gate_blocked: true, agent_run_id: agent_run_id }
        end

        if goal == "analyze_issue" && continuation_mode == "acceptance_audit"
          # This remains an activity boundary rather than a coding-container
          # workflow step. The assessment's Llm::Request owns its disposable
          # isolated text container and cleanup, preserving replay history
          # while avoiding checkout and coding-agent capabilities.
          run_activity(Activities::RunAcceptanceAuditActivity,
            { agent_run_id: agent_run_id }, start_to_close_timeout: [ issue_goal_timeout_seconds, 330 ].max,
            retry_policy: NO_RETRY)
          agent_step_succeeded = true
          return { success: true, agent_run_id: agent_run_id, acceptance_audit: true }
        end

        if goal == "analyze_issue"
          # AnalyzeIssueActivity owns the isolated text request. Keep this
          # branch ahead of coding-container provisioning: it needs neither a
          # checkout nor agent tools, and the activity boundary is replay-safe.
          result = run_activity(Activities::AnalyzeIssueActivity,
            { agent_run_id: agent_run_id },
            start_to_close_timeout: issue_goal_timeout_seconds,
            retry_policy: NO_RETRY)

          unless result.is_a?(Hash) && result.key?(:sufficient_context)
            raise Temporalio::Error::ApplicationError.new(
              "AnalyzeIssueActivity returned an invalid result payload",
              type: "AnalyzeIssueInvalidResult",
              non_retryable: true
            )
          end

          followup_goal = result[:sufficient_context] ? "create_pr" : "enhance_issue"
          run_activity(Activities::CreateFollowupRunActivity,
            { agent_run_id: agent_run_id, goal: followup_goal },
            timeout: 30)

          agent_step_succeeded = true
          return { success: true, agent_run_id: agent_run_id, **result.slice(:sufficient_context) }
        end

        # @spec REVIEW-VERIFY-001 — pilot dispatch for the review-goal pipeline.
        # When the project's pilot flag is on, ResolveReviewPipelineActivity
        # returns pipeline: "verified" and we run the Find → Verify →
        # Synthesize pipeline directly instead of provisioning a container
        # and running the containerized reviewer. The patched gate keeps
        # non-patched workflows on the container path, so a rollback to a
        # worker without this branch does not break in-flight runs.
        if goal == "review" && Temporalio::Workflow.patched("review-independent-verification-v1")
          pipeline_result = run_activity(Activities::ResolveReviewPipelineActivity,
            { agent_run_id: agent_run_id }, timeout: 30, retry_policy: NO_RETRY)

          if pipeline_result[:pipeline] == "verified"
            run_activity(Activities::RunVerifiedReviewActivity,
              { agent_run_id: agent_run_id },
              start_to_close_timeout: 1800,
              retry_policy: NO_RETRY)

            run_activity(Activities::CompleteReviewGoalActivity,
              { agent_run_id: agent_run_id }, timeout: 30, retry_policy: NO_RETRY)

            agent_step_succeeded = true
            return { success: true, agent_run_id: agent_run_id }
          end
        end

        # Step 1.5: Provision service containers (database, redis, etc.)
        # Always run unconditionally — the activity returns {} when no services
        # are configured. Avoids DB queries inside the workflow, which would
        # break Temporal's deterministic replay requirement.
        run_activity(Activities::ProvisionServicesActivity,
          { agent_run_id: agent_run_id }, timeout: 120)

        # Step 1.6: Provision MCP servers (npx stdio + docker_image sidecars).
        # Always run unconditionally — returns empty lists when no MCP servers
        # are configured. Must run before container provisioning so sidecar
        # URLs are available when the agent starts.
        # @spec TEMPORAL-ORCHESTRATION-033
        Temporalio::Workflow.deprecate_patch("provision_mcp_servers_v1")
        run_activity(Activities::ProvisionMcpServersActivity,
          { agent_run_id: agent_run_id }, timeout: 120)

        # Step 1.7: Provision the verification browser container (RDR-045
        # Phase 2). Skipped when the project has not enabled verification.
        # The activity returns immediately with status="skipped" in that
        # case so verification-disabled projects incur no Docker overhead.
        # Must run after ProvisionMcpServersActivity so the playwright-mcp
        # stdio server's `CDP_URL` env points at a live browser container
        # when the agent starts.
        if Temporalio::Workflow.patched("agent-execution-provision-browser-container-v1")
          run_activity(Activities::ProvisionBrowserContainerActivity,
            { agent_run_id: agent_run_id }, timeout: 180)
        end

        # Step 2: Provision the execution environment (with empty workspace directory).
        # The activity heartbeats while provisioning so a workflow
        # cancellation interrupts an in-flight provision promptly (within one
        # heartbeat interval) instead of waiting for start_to_close.
        #
        # No heartbeat_timeout is set: a heartbeat only proves the Ruby worker
        # thread is alive, not that Docker pull/create/start is making
        # progress, so a heartbeat_timeout would never fire for a wedged Docker
        # call. start_to_close therefore remains the bound for stuck
        # provisioning. Tying heartbeats to observable progress is impractical
        # here because create/start are opaque blocking Docker calls with no
        # sub-call progress signal — a progress-tied timeout tight enough to
        # beat start_to_close would risk false positives on healthy-but-slow
        # pulls, while a safe one offers no speedup. The activity is
        # idempotent, so a retry after a start_to_close timeout reuses any
        # live container instead of creating a duplicate.
        run_activity(Activities::ProvisionContainerActivity,
          { agent_run_id: agent_run_id, container_host: planned_container_host }.compact, timeout: 60)

        # Step 2b: Verify the credential proxy is healthy before git operations.
        # Clone and push depend on the proxy for git authentication. When the
        # Rails app is down (e.g. PendingMigration), the proxy is unreachable
        # and git operations fail. This check polls until the proxy recovers,
        # effectively pausing the workflow until credentials are available.
        skip_clone = goal.in?(%w[create_issue analyze_issue]) && source_pull_request_number.blank?
        unless skip_clone
          # @spec TEMPORAL-ORCHESTRATION-033
          Temporalio::Workflow.deprecate_patch("check_proxy_health_before_clone")
          ensure_proxy_healthy(agent_run_id)
        end

        # Step 3: Clone repo and create branch inside the container.
        # Skip clone for create_issue goals without a source PR — the agent
        # only needs the GitHub API proxy, not repository code.
        # Review goals always need the repo to examine code.
        unless skip_clone
          run_activity(Activities::CloneRepoActivity,
            { agent_run_id: agent_run_id }, timeout: 180, heartbeat_timeout: DEFAULT_HEARTBEAT_TIMEOUT)
        end

        # Step 3b: For existing PR runs without a custom prompt, rebase and build a rich prompt.
        # Skip for review goals — they use their own review-specific prompt and
        # don't need the PR-editing prompt that instructs the agent to commit fixes.
        pr_run_without_prompt = source_pull_request_number.present? && custom_prompt.blank? && goal != "review"
        pr_prompt_result = {}
        branch_changed_before_agent = false
        if pr_run_without_prompt
          rebase_result = run_activity(Activities::RebaseBranchActivity,
            { agent_run_id: agent_run_id }, timeout: 120)
          branch_changed_before_agent = rebase_result[:branch_changed] == true

          pr_prompt_result = run_activity(Activities::PreparePrPromptActivity,
            { agent_run_id: agent_run_id,
              focus: focus,
              rebase_succeeded: rebase_result[:rebase_succeeded] }, timeout: 60)
        end

        # Native maintenance analyzers run only after the pinned checkout is
        # available, and only inside the existing execution environment. Their
        # output is advisory candidate evidence for the agent, never a gate.
        if goal == "maintenance" && Temporalio::Workflow.patched("agent-execution-maintenance-tool-evidence-v1")
          analyzer_input = { agent_run_id: agent_run_id }
          analyzer_timeout = MaintenanceRuns::ToolEvidence::ACTIVITY_TIMEOUT
          if execution_deadline
            remaining_seconds = [ (execution_deadline - Temporalio::Workflow.now).ceil, 1 ].max
            analyzer_timeout = [ analyzer_timeout, remaining_seconds ].min
            analyzer_input[:time_limit_seconds] = [
              remaining_seconds - MaintenanceRuns::ToolEvidence::TIME_BUDGET_COMPLETION_BUFFER,
              0
            ].max
          end
          run_activity(Activities::CollectMaintenanceToolEvidenceActivity,
            analyzer_input, timeout: analyzer_timeout,
            retry_policy: NO_RETRY)
        end

        # Step 4: Run the agent (long timeout, limited retry for worker recovery)
        # Budget based on the expected runner attempts for this run
        # (from CreateAgentRunActivity), plus a small Temporal buffer.
        # Issue goals use a shorter timeout since they only need to create
        # a GitHub issue via curl, not write code.
        per_runner_timeout = if goal.in?(%w[create_issue analyze_issue])
          issue_goal_timeout_seconds
        else
          agent_timeout_seconds
        end
        activity_timeout = (per_runner_timeout * runner_attempt_count) + 300

        # Cap the activity timeout by the project's max execution time limit
        # (plus a buffer for Temporal overhead). This ensures runs are terminated
        # even when the per-runner timeout budget is larger.
        if execution_deadline
          remaining_seconds = [ (execution_deadline - Temporalio::Workflow.now).ceil, 0 ].max
          execution_limit = remaining_seconds + 300
          activity_timeout = [ activity_timeout, execution_limit ].min
        elsif max_execution_seconds
          execution_limit = max_execution_seconds + 300
          activity_timeout = [ activity_timeout, execution_limit ].min
        end
        activity_timeout = [ activity_timeout, audit_timeout_seconds ].min if audit_timeout_seconds
        audit_deadline = Temporalio::Workflow.now + audit_timeout_seconds if audit_timeout_seconds
        runner_step_reached = true
        agent_result = run_activity(Activities::RunAgentActivity,
          { agent_run_id: agent_run_id },
          start_to_close_timeout: activity_timeout,
          **(audit_timeout_seconds ? { schedule_to_close_timeout: activity_timeout } : {}),
          heartbeat_timeout: 120,
          retry_policy: RUN_AGENT_RETRY_POLICY)

        if agent_result[:paused]
          return { success: false, paused: true, agent_run_id: agent_run_id }
        end

        unless agent_result[:success]
          raise Temporalio::Error::ApplicationError.new(
            "Agent execution failed",
            type: "AgentExecutionFailed"
          )
        end

        agent_step_succeeded = true

        if goal == "layered_verification_audit" && Temporalio::Workflow.patched("layered-verification-audit-completion-v1")
          if Temporalio::Workflow.patched("layered-verification-audit-result-ingestion-v1")
            if Temporalio::Workflow.patched("layered-verification-formal-checks-v1")
              remaining_audit_seconds = audit_deadline && [ (audit_deadline - Temporalio::Workflow.now).ceil, 0 ].max
              if remaining_audit_seconds.nil? || remaining_audit_seconds.positive?
                run_activity(Activities::RunLayeredVerificationChecksActivity,
                  { agent_run_id: agent_run_id }, timeout: remaining_audit_seconds || 30, retry_policy: NO_RETRY)
              end
            end
            run_activity(Activities::RecordLayeredVerificationResultsActivity,
              { agent_run_id: agent_run_id }, timeout: 30, retry_policy: NO_RETRY)
          end
          audit_result = run_activity(Activities::CompleteLayeredVerificationAuditActivity,
            { agent_run_id: agent_run_id }, timeout: 30, retry_policy: NO_RETRY)

          return { success: true, agent_run_id: agent_run_id, coverage: audit_result[:coverage] }
        end

        # @spec ISSUE-ENHANCEMENT-006 ISSUE-ENHANCEMENT-014
        if goal == "enhance_issue"
          # Containerized enhance_issue: the agent explored the repo and
          # produced structured JSON output.  EnhanceIssueActivity (post-run
          # mode) reads the output, posts the comment, and applies labels
          # (RDR-052 Phase 1).
          enhance_result = run_activity(Activities::EnhanceIssueActivity,
            { agent_run_id: agent_run_id, post_run: true },
            start_to_close_timeout: 300,
            retry_policy: NO_RETRY)

          # Handoff: when enhancement concludes the issue is ready, queue a
          # create_pr follow-up so the analyze->enhance loop converges instead
          # of leaving the issue in the non-eligible `completed` paid_state
          # forever. Mirrors the analyze_issue branch's CreateFollowupRunActivity
          # pattern (#3842).
          if enhance_result.is_a?(Hash) && enhance_result[:sufficient_context] == true
            run_activity(Activities::CreateFollowupRunActivity,
              { agent_run_id: agent_run_id, goal: "create_pr" },
              timeout: 30)
          end

          return { success: true, agent_run_id: agent_run_id, **enhance_result.slice(:sufficient_context) }
        end

        if goal == "create_issue"
          # Issue goal: check if the agent created an issue via the proxy
          issue_result = run_activity(Activities::CompleteIssueGoalActivity,
            { agent_run_id: agent_run_id }, timeout: 30)

          # Fallback: if the agent didn't create an issue directly, create one
          # from the agent's output using the platform's GitHub integration.
          if issue_result[:issue_created] == false && !issue_result[:skipped]
            # Check for cross-repo issue plan before falling back to single-issue creation
            cross_repo_result = run_activity(Activities::ParseCrossRepoIssuePlanActivity,
              { agent_run_id: agent_run_id }, timeout: 30, retry_policy: NO_RETRY)

            plan = cross_repo_result[:plan]

            if plan
              create_cross_repo_issue_pair(agent_run_id, plan)
            else
              # Check for multi-issue decomposition plan before falling back to single-issue creation
              multi_issue_result = run_activity(Activities::ParseMultiIssuePlanActivity,
                { agent_run_id: agent_run_id }, timeout: 30, retry_policy: NO_RETRY)

              multi_plan = multi_issue_result[:plan]

              if multi_plan
                create_multiple_issues(agent_run_id, multi_plan)
              else
                # Longer timeout: includes an agent_harness LLM call for title
                # generation, plus GitHub API and DB writes.
                run_activity(Activities::CreateGithubIssueActivity,
                  { agent_run_id: agent_run_id }, timeout: 120, retry_policy: NO_RETRY)
              end
            end
          end
        elsif goal == "review"
          # Review goal: complete the run — all output is PR comments posted
          # by the agent via the GitHub API proxy during execution.
          run_activity(Activities::CompleteReviewGoalActivity,
            { agent_run_id: agent_run_id }, timeout: 30, retry_policy: NO_RETRY)
        elsif goal == "maintenance"
          # Maintenance goal (RDR-075): report-only. Never push a branch or
          # create a pull request; a completed investigation with no findings
          # is a success, and a write-boundary violation fails loudly with
          # the collected evidence preserved.
          # @spec MAINT-020
          maintenance_result = run_activity(Activities::CompleteMaintenanceRunActivity,
            { agent_run_id: agent_run_id, has_changes: agent_result[:has_changes] == true },
            timeout: 30, retry_policy: NO_RETRY)
          return maintenance_result unless maintenance_result[:success]
        elsif agent_result[:has_changes] || branch_changed_before_agent
          # Step 5: Push branch (inside container)
          # Re-check proxy health before push — the agent may have run for
          # a long time and the proxy could have gone down in the meantime.
          ensure_proxy_healthy(agent_run_id)

          run_activity(Activities::PushBranchActivity,
            { agent_run_id: agent_run_id }, timeout: 60, heartbeat_timeout: DEFAULT_HEARTBEAT_TIMEOUT)

          if source_pull_request_number
            resolve_followup_review_threads_after_push(agent_run_id, pr_run_without_prompt, pr_prompt_result)

            # Existing PR: mark complete with existing PR details. The
            # activity's own deadline discipline bounds the conflict-repair
            # scope assessment and its publication inside this finite
            # envelope; queue, deadline, and retry policy are unchanged
            # (#5310). @spec TEMPORAL-ORCHESTRATION-018
            complete_result = run_activity(Activities::CompleteExistingPrRunActivity,
              { agent_run_id: agent_run_id }, timeout: 60)

            # New commits invalidate prior bot feedback, so request a fresh
            # review-bot review for any still-active PR phase.
            unless complete_result[:skipped]
              if complete_result[:pr_review_phase].in?(%w[draft restarted ready escalated])
                request_review_bot_review(project_id, source_pull_request_number)
              end

              # Draft a decision record for existing PR changes (best-effort)
              draft_decision_record(agent_run_id)
              queue_refactor_followup_if_needed(
                goal: goal,
                tdd_phase: tdd_phase,
                tdd_returned_to_test_review: complete_result[:tdd_returned_to_test_review],
                project_id: project_id,
                issue_id: issue_id,
                source_pull_request_number: source_pull_request_number,
                focus: focus,
                runner_id: runner_id,
                initiating_user_id: input[:initiating_user_id]
              )
            end
          else
            # @spec PARTIAL-CLOSEOUT-029
            if Temporalio::Workflow.patched("source-closure-disposition-v1")
              if Temporalio::Workflow.patched("source-closure-recovery-v1")
                assessment_result = assess_source_closure_or_park(agent_run_id)
                return { success: true, waiting_for_recovery: true, agent_run_id: agent_run_id } if assessment_result[:waiting]
              else
                run_activity(Activities::AssessSourceClosureActivity,
                  { agent_run_id: agent_run_id }, timeout: 120)
              end
            end

            # Step 6: Create PR
            pr_result = run_activity(Activities::CreatePullRequestActivity,
              { agent_run_id: agent_run_id }, timeout: 120)

            unless pr_result[:skipped] || pr_result[:pull_request_url].blank?
              # A PR can be an intentionally partial closeout. Reconcile its
              # remaining acceptance work BEFORE completing the parent issue:
              # when gaps remain, the parent must stay incomplete and
              # dependency-blocked (#4119), so the workflow skips
              # UpdateIssueWithPrActivity — whose completion path also gates
              # trigger-label removal — and leaves the parent re-pickable by
              # auto-pick once the gap owners resolve, through the
              # partial-closeout re-audit exception to the merged-PR guard in
              # AutoPick::DefaultCandidateSource. The activity retains
              # retry state if GitHub is down. # @spec NO-OUTPUT-ISSUE-007
              #
              # The new branch is gated on `partial-closeout-reconciliation-v1`
              # so workflows that started on the pre-reconcile code path
              # (which ran UpdateIssueWithPrActivity directly) replay the same
              # event sequence on a worker running this code, rather than
              # emitting a brand-new ReconcilePartialCloseoutActivity before
              # the already-recorded UpdateIssueWithPrActivity and failing
              # with nondeterministic-history. Workflows started on or after
              # the patch marker take the new path; see docs/PATCH_GUARDS.md.
              if Temporalio::Workflow.patched("partial-closeout-reconciliation-v1")
                # The assessment has a 60-second request budget. Leave the rest
                # of this activity budget for timeout cleanup and reconciliation.
                reconcile_result = run_activity(Activities::ReconcilePartialCloseoutActivity,
                  { agent_run_id: agent_run_id }, timeout: 120)

                # CreatePullRequestActivity marks its source run terminal before
                # returning. Keep advancement as a separate, post-completion
                # activity so continuation admission can retain its in-flight-run
                # protection for every other run on this issue. The patch guard
                # preserves histories that recorded reconciliation before this
                # activity existed. # @spec PARTIAL-CLOSEOUT-024
                if Temporalio::Workflow.patched("partial-closeout-advance-v1")
                  run_activity(Activities::AdvancePartialCloseoutActivity,
                    { agent_run_id: agent_run_id }, timeout: 30)
                end

                # Step 7: Update issue with PR link. Full closeout: complete the
                # parent. Partial closeout: keep the parent incomplete, but post
                # the PR-link evidence on it (idempotent) so the partial PR is
                # visible where the dependency-blocked remaining work is shown.
                if reconcile_result[:gaps_remain]
                  run_activity(Activities::PostPartialCloseoutEvidenceActivity,
                    { agent_run_id: agent_run_id, pull_request_url: pr_result[:pull_request_url] }, timeout: 30)
                else
                  run_activity(Activities::UpdateIssueWithPrActivity,
                    { agent_run_id: agent_run_id, pull_request_url: pr_result[:pull_request_url] }, timeout: 30)
                end
              else
                run_activity(Activities::UpdateIssueWithPrActivity,
                  { agent_run_id: agent_run_id, pull_request_url: pr_result[:pull_request_url] }, timeout: 30)
              end

              # Step 8: Request review-bot review on the new draft PR (best-effort)
              request_review_bot_review(project_id, pr_result[:pull_request_number])

              # Step 9: Capture screenshots for UI PRs (best-effort)
              capture_screenshots(agent_run_id)

              # Step 10: Draft a decision record (best-effort)
              draft_decision_record(agent_run_id)

              # Step 11: Chain into lid_planning for create_feature runs
              # when the project is LID-enabled (RDR-053 Phase 4).
              # Gated behind a Temporal patch so a rollback to a worker
              # without this step does not break in-flight workflows.
              if goal == "create_feature" && Temporalio::Workflow.patched("create-feature-lid-chaining-v1")
                chain_lid_planning(agent_run_id, pr_result)
              end
            end
          end
        else
          # No changes produced by agent

          # Pre-#5288 no-change histories recorded the ResolveReviewThreads
          # command HERE — before MarkAgentRunCompleteActivity — whenever the
          # agent reported the feedback already addressed. Evaluate the patch
          # once, at the point where old and new code diverge, so the marker
          # anchors deterministically. Old histories (no marker) replay the
          # recorded command in its recorded position; new executions never
          # trust a bare agent assertion and instead run the evidence-backed
          # assessment after completion (below). A single execution does
          # exactly one of the two. # @spec FOCUSED-RUN-011
          evidence_backed_followup = Temporalio::Workflow.patched("evidence-backed-followup-review-resolution-v1")
          unless evidence_backed_followup
            replay_legacy_no_change_review_resolution(agent_run_id, source_pull_request_number,
              pr_run_without_prompt, pr_prompt_result, agent_result)
          end

          if goal == "analyze_issue" && issue_id.present?
            # Analyze-issue runs assess readiness without producing code changes.
            # Mark complete and persist the "analyzed" state so the issue is
            # recognized as assessed and ready for a follow-up implementation run.
            run_activity(Activities::MarkAgentRunCompleteActivity,
              { agent_run_id: agent_run_id, reason: "no_changes" }, timeout: 30)
          elsif goal.in?(%w[create_feature lid_planning]) && issue_id.present?
            # create_feature and lid_planning produce docs-only PRs from
            # prompt builders, not from issues. No changes means the agent
            # failed to produce output — mark complete without posting a
            # needs_input comment (the run's issue is a tracking artifact,
            # not the source of work).
            run_activity(Activities::MarkAgentRunCompleteActivity,
              { agent_run_id: agent_run_id, reason: "no_changes" }, timeout: 30)
          elsif issue_id.present? && !source_pull_request_number
            # Issue-based run with no code changes / no PR: classify as
            # needs_input or recommend_close and post an actionable GitHub comment.
            ownership_guard = Temporalio::Workflow.patched("no-output-execution-ownership-v1")
            no_output_result = run_activity(Activities::HandleNoOutputIssueRunActivity, # @spec NO-OUTPUT-ISSUE-010
              { agent_run_id: agent_run_id,
                output_present: agent_result.fetch(:output_present, false) }, timeout: 120)
            # @spec NO-OUTPUT-ISSUE-013
            if ownership_guard && no_output_result.is_a?(Hash) && no_output_result[:skipped] &&
                %w[execution_changed run_state_changed].include?(no_output_result[:outcome])
              preserve_replaced_execution = no_output_result[:outcome] == "execution_changed"
              return { success: true, agent_run_id: agent_run_id }.merge(no_output_result)
            end
          else
            # Non-issue run or existing-PR run: mark completed
            complete_result = run_activity(Activities::MarkAgentRunCompleteActivity,
              { agent_run_id: agent_run_id, reason: "no_changes" }, timeout: 30)
          end

          # Still request a review-bot review for existing PR runs: the
          # previous run may have pushed a fix the bot has not reviewed yet.
          if source_pull_request_number && !complete_result[:skipped]
            if evidence_backed_followup
              assess_no_change_followup_review_threads(agent_run_id, pr_run_without_prompt, pr_prompt_result)
            end
            request_review_bot_review(project_id, source_pull_request_number)
            queue_refactor_followup_if_needed(
              goal: goal,
              tdd_phase: tdd_phase,
              tdd_returned_to_test_review: complete_result[:tdd_returned_to_test_review],
              project_id: project_id,
              issue_id: issue_id,
              source_pull_request_number: source_pull_request_number,
              focus: focus,
              runner_id: runner_id,
              initiating_user_id: input[:initiating_user_id]
            )
          end
        end

        { success: true, agent_run_id: agent_run_id }

      rescue => e
        workflow_error = e
        raise_if_canceled!(e)
        request_project_resync(project_id) if stale_pull_request_error?(e)

        # Preserve actual observations without turning a failed audit into a
        # successful run. Version this additional activity for history replay.
        # @spec LAYERED-VERIFY-024
        if agent_run_id && goal == "layered_verification_audit" &&
            Temporalio::Workflow.patched("layered-verification-partial-outcomes-v1")
          begin
            run_activity(Activities::RecordLayeredVerificationResultsActivity,
              { agent_run_id: agent_run_id }, timeout: 30, retry_policy: NO_RETRY)
          rescue => recording_error
            raise_if_canceled!(recording_error)
            Temporalio::Workflow.logger.warn("Could not retain partial audit results: #{recording_error.class.name}")
          end
        end

        # Mark agent run as failed.
        # Temporal wraps activity errors in ActivityError — unwrap to get the
        # actual error message from our ApplicationError. Without this, every
        # failure is recorded as the opaque "Activity task failed".
        mark_run_failed(
          {
            agent_run_id: agent_run_id,
            error: unwrap_error_message(e),
            failure_type: unwrap_error_type(e)
          }, preserve_error: true)

        raise

      ensure
        # SDK task interruptions must fail the activation without yielding cleanup commands.
        pending_error = $!
        task_interrupted = pending_error && !pending_error.is_a?(StandardError) && !pending_error.equal?(inherited_error)
        cleanup_permitted = (!cleanup_after_outcome || !task_interrupted) && !preserve_replaced_execution
        cleanup_ownership = {}
        # Cleanup container (including workspace directory) and worktree DB records.
        # Each cleanup retries transient Docker failures (up to 5 attempts with exponential
        # backoff). Per-attempt timeout is 120s; schedule_to_close_timeout caps total wall
        # time per cleanup activity at 5 minutes to prevent the ensure block from stalling.
        # Failures are logged but do not mask the primary workflow outcome.
        #
        # Guardrail pauses preserve the persisted AgentRun state and violation context for
        # user review, but resume! re-queues a fresh execution rather than reusing the
        # in-flight runtime artifacts from the interrupted attempt.
        #
        # When the agent step completed successfully but the workflow failed for an
        # unknown reason (e.g. push or PR creation failure), retain the container
        # temporarily for diagnostics and possible work recovery.
        #
        # Skip cleanup activities when agent_run_id is not present — calling
        # AgentRun.find(nil) would raise and waste retry budget on a known no-op.
        if agent_run_id.present? && cleanup_permitted
          cleanup_ownership = resolve_cleanup_ownership(agent_run_id)
          retain = should_retain_container?(agent_step_succeeded, workflow_error)

          if retain
            begin
              retain_result = run_cleanup_activity(Activities::RetainContainerActivity,
                { agent_run_id: agent_run_id },
                start_to_close_timeout: 30, schedule_to_close_timeout: 120,
                retry_policy: Temporalio::RetryPolicy.new(max_attempts: 3, initial_interval: 1))
              # Only skip cleanup if the activity explicitly reports the container was retained.
              retain = retain_result.is_a?(Hash) && retain_result[:retained] == true
            rescue => e
              Temporalio::Workflow.logger.warn(
                message: "agent_execution.retain_container_failed",
                agent_run_id: agent_run_id,
                error_class: e.class.name,
                error: e.message
              )
              # Fall through to normal cleanup if retention fails
              retain = false
            end
          end

          if cleanup_ownership[:container] && !retain
            begin
              run_cleanup_activity(Activities::CleanupContainerActivity,
                { agent_run_id: agent_run_id },
                start_to_close_timeout: 120, schedule_to_close_timeout: 300,
                retry_policy: CLEANUP_RETRY_POLICY)
            rescue => e
              Temporalio::Workflow.logger.warn(
                message: "agent_execution.cleanup_container_failed",
                agent_run_id: agent_run_id,
                error_class: e.class.name,
                error: e.message
              )
            end
          end

          if cleanup_ownership[:mcp_servers]
            begin
              run_cleanup_activity(Activities::CleanupMcpServersActivity,
                { agent_run_id: agent_run_id },
                start_to_close_timeout: 120, schedule_to_close_timeout: 300,
                retry_policy: CLEANUP_RETRY_POLICY)
            rescue => e
              Temporalio::Workflow.logger.warn(
                message: "agent_execution.cleanup_mcp_servers_failed",
                agent_run_id: agent_run_id,
                error_class: e.class.name,
                error: e.message
              )
            end
          end

          if cleanup_ownership[:services]
            begin
              run_cleanup_activity(Activities::CleanupServicesActivity,
                { agent_run_id: agent_run_id },
                start_to_close_timeout: 120, schedule_to_close_timeout: 300,
                retry_policy: CLEANUP_RETRY_POLICY)
            rescue => e
              Temporalio::Workflow.logger.warn(
                message: "agent_execution.cleanup_services_failed",
                agent_run_id: agent_run_id,
                error_class: e.class.name,
                error: e.message
              )
            end
          end

          if cleanup_ownership[:worktree]
            begin
              run_cleanup_activity(Activities::CleanupWorktreeActivity,
                { agent_run_id: agent_run_id },
                start_to_close_timeout: 120, schedule_to_close_timeout: 300,
                retry_policy: CLEANUP_RETRY_POLICY)
            rescue => e
              Temporalio::Workflow.logger.warn(
                message: "agent_execution.cleanup_worktree_failed",
                agent_run_id: agent_run_id,
                error_class: e.class.name,
                error: e.message
              )
            end
          end
        end

        # Enqueue a janitor job as a second cleanup pass outside the workflow
        # lifecycle. If the retries above succeeded this is a no-op; if they
        # failed the janitor provides another attempt at cleanup outside the workflow.
        # For retained containers the janitor respects the retention TTL.
        begin
          if agent_run_id.present? && cleanup_ownership[:janitor]
            # TODO(#5268): remove after the patch-guard sweep confirms no
            # pre-control-routing AgentExecutionWorkflow history remains.
            control_route = Temporalio::Workflow.patched("enqueue-janitor-control-routing-v1")
            routing = control_route ? { task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120 } : {}
            run_cleanup_activity(Activities::EnqueueJanitorActivity,
              { agent_run_id: agent_run_id },
              start_to_close_timeout: 10,
              retry_policy: Temporalio::RetryPolicy.new(max_attempts: 3, initial_interval: 1), **routing)
          end
        rescue => e
          Temporalio::Workflow.logger.warn(
            message: "agent_execution.enqueue_janitor_failed",
            agent_run_id: agent_run_id,
            error_class: e.class.name,
            error: e.message
          )
        end

        # Re-queue pre-runner infrastructure failures (Docker pull errors, DNS
        # failures) instead of leaving the run permanently failed. Containers
        # have already been cleaned up at this point, so the re-queued run will
        # provision fresh infrastructure on retry.
        if cleanup_permitted && agent_run_id.present? && workflow_error && !runner_step_reached
          error_msg = unwrap_error_message(workflow_error)
          if pre_runner_infra_error?(error_msg)
            begin
              run_cleanup_activity(Activities::RequeueInfraFailureActivity,
                { agent_run_id: agent_run_id },
                start_to_close_timeout: 30,
                retry_policy: NO_RETRY)
            rescue => e
              Temporalio::Workflow.logger.warn(
                message: "agent_execution.infra_requeue_failed",
                agent_run_id: agent_run_id,
                error_class: e.class.name,
                error: e.message
              )
            end
          end
        end
      end
    end

    # @spec TEMPORAL-ORCHESTRATION-016
    def resolve_cleanup_ownership(agent_run_id)
      return legacy_cleanup_ownership unless Temporalio::Workflow.patched("cleanup-owned-resources-v1")

      # This runs at the start of the ensure block, so the workflow token may
      # already be cancelled. run_cleanup_activity's detached cancellation
      # keeps the resolver schedulable in that case instead of inheriting the
      # cancelled token and raising before any owned-resource cleanup below
      # runs. Routed to the bounded poll/control queue because it is a cheap
      # metadata read, not the expensive cleanup/AI work that stays on the
      # agent queue.
      run_cleanup_activity(Activities::ResolveCleanupOwnershipActivity, { agent_run_id: agent_run_id },
        start_to_close_timeout: 10, schedule_to_close_timeout: 30, retry_policy: NO_RETRY,
        task_queue: Paid::POLL_TASK_QUEUE)
    rescue => error
      Temporalio::Workflow.logger.warn(
        message: "agent_execution.cleanup_ownership_unavailable",
        agent_run_id: agent_run_id,
        error_class: error.class.name,
        error: error.message
      )
      legacy_cleanup_ownership
    end

    def legacy_cleanup_ownership
      { container: true, mcp_servers: true, services: true, worktree: true, janitor: true }
    end

    def queue_refactor_followup_if_needed(goal:, tdd_phase:, tdd_returned_to_test_review:, project_id:, issue_id:, source_pull_request_number:, focus:, runner_id:, initiating_user_id:)
      return unless goal == "create_pr"
      return unless tdd_phase == "test_fixing"
      return if tdd_returned_to_test_review
      return if source_pull_request_number.blank?

      run_activity(Activities::QueueAgentRunActivity,
        {
          project_id: project_id,
          issue_id: issue_id,
          source_pull_request_number: source_pull_request_number,
          goal: "create_pr",
          focus: focus,
          runner_id: runner_id,
          initiating_user_id: initiating_user_id,
          tdd_phase: "refactor"
        }.compact,
        timeout: 30)
    end

    private

    # @spec PARTIAL-CLOSEOUT-044
    def assess_source_closure_or_park(agent_run_id)
      extended_budget = Temporalio::Workflow.patched("source-closure-cli-budget-v1")
      assessment_input = { agent_run_id: agent_run_id }
      assessment_input[:extended_cli_budget] = true if extended_budget
      deadline = extended_budget ? { timeout: 540, schedule_to_close_timeout: 1800 } : { timeout: 120 }
      run_activity(Activities::AssessSourceClosureActivity, assessment_input, **deadline,
        retry_policy: SOURCE_CLOSURE_RETRY_POLICY)
      { waiting: false }
    rescue => e
      raise_if_canceled!(e)
      raise unless retry_exhausted_activity_error?(e)

      category = activity_failure_category(e)
      if category.nil? && e.cause.is_a?(Temporalio::Error::TimeoutError) &&
          Temporalio::Workflow.patched("source-closure-timeout-cause-v1")
        category = "timeout"
      end
      raise unless Llm::AnalyzePartialCloseout::RECOVERABLE_CATEGORIES.include?(category)
      if category == "unsuccessful_response"
        raise unless Temporalio::Workflow.patched("source-closure-unsuccessful-response-recovery-v1")
      end

      park_source_closure_recovery(
        agent_run_id: agent_run_id, category: category, attempts: SOURCE_CLOSURE_RETRY_POLICY.max_attempts
      )
      { waiting: true }
    end

    # Keep the short, durable state publication schedulable while long-running
    # assessment workers are saturated. The patch preserves commands already
    # recorded on the agent queue; the activity itself keeps its existing retry
    # policy and 30-second execution timeout.
    # @spec PARTIAL-CLOSEOUT-044 TEMPORAL-ORCHESTRATION-017
    def park_source_closure_recovery(input)
      # TODO(#5268): remove after the patch-guard sweep confirms no
      # pre-control-routing AgentExecutionWorkflow history remains.
      control_route = Temporalio::Workflow.patched("source-closure-recovery-control-routing-v1")
      routing = control_route ? { task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120 } : {}
      run_activity(Activities::ParkSourceClosureRecoveryActivity, input, timeout: 30, **routing)
    end

    def pre_runner_infra_error?(error_message)
      msg = error_message.to_s.downcase
      PRE_RUNNER_INFRA_PATTERNS.any? { |pattern| msg.include?(pattern.downcase) }
    end

    def stale_pull_request_error?(error)
      cause = error.respond_to?(:cause) ? error.cause : nil
      cause.is_a?(Temporalio::Error::ApplicationError) && cause.type == "StalePullRequest"
    end

    def check_quality_gate(project_id:, issue_id:, agent_run_id:, source_pull_request_number:)
      run_activity(Activities::CheckQualityGateActivity,
        {
          project_id: project_id,
          issue_id: issue_id,
          agent_run_id: agent_run_id,
          source_pull_request_number: source_pull_request_number,
          workflow_id: current_workflow_id,
          workflow_type: "AgentExecutionWorkflow"
        }.compact,
        timeout: 30,
        retry_policy: NO_RETRY)
    end

    def quality_gate_error(gate_result)
      metrics = Array(gate_result[:breaches]).map { |breach| breach[:metric] }.join(", ")
      return "Quality gate blocked this run" if metrics.blank?

      "Quality gate blocked this run: #{metrics}"
    end

    def current_workflow_id
      Temporalio::Workflow.info.workflow_id
    rescue StandardError
      nil
    end

    # Requests a review from the project's configured review bot (Copilot,
    # Codex, etc.). The activity resolves the reviewer from project settings
    # when :reviewers is not supplied, so the workflow does not need to know
    # which bot is enabled.
    #
    def request_review_bot_review(project_id, pr_number)
      return unless pr_number

      run_activity(Activities::RequestReviewActivity,
        { project_id: project_id, pr_number: pr_number }, timeout: 60)
    rescue Temporalio::Error::CanceledError
      raise
    rescue => e
      Temporalio::Workflow.logger.warn(
        message: "agent_execution.review_bot_request_failed",
        project_id: project_id,
        pr_number: pr_number,
        error: e.message
      )
    end

    # @spec FOCUSED-RUN-011
    def resolve_followup_review_threads_after_push(agent_run_id, pr_run_without_prompt, prompt_result)
      return unless pr_run_without_prompt && prompt_result[:review_thread_ids].present?

      resolve_followup_review_threads_with_evidence(agent_run_id, prompt_result[:review_thread_ids])
    end

    # New-position evidence-backed resolution for no-change existing-PR
    # follow-ups. The caller runs this only under the patch; old histories took
    # the legacy compatibility branch instead. # @spec FOCUSED-RUN-011
    def assess_no_change_followup_review_threads(agent_run_id, pr_run_without_prompt, prompt_result)
      return unless pr_run_without_prompt && prompt_result[:review_thread_ids].present?

      resolve_followup_review_threads_with_evidence(agent_run_id, prompt_result[:review_thread_ids])
    end

    # Pre-#5288 compatibility branch. Reproduces the exact ResolveReviewThreads
    # command the old no-change path recorded before MarkAgentRunCompleteActivity
    # so an old history replays deterministically. The caller gates this on the
    # absence of the evidence-backed patch, so new executions never reach it.
    # @spec FOCUSED-RUN-011
    def replay_legacy_no_change_review_resolution(agent_run_id, source_pull_request_number, pr_run_without_prompt, prompt_result, agent_result)
      return unless source_pull_request_number && pr_run_without_prompt &&
        prompt_result[:includes_review_threads] &&
        prompt_result[:review_thread_ids].present? &&
        agent_result[:review_threads_already_addressed]

      resolve_review_threads(agent_run_id, thread_ids: prompt_result[:review_thread_ids])
    end

    def resolve_followup_review_threads_with_evidence(agent_run_id, thread_ids)
      if Temporalio::Workflow.patched("evidence-backed-followup-review-resolution-v1")
        resolution = run_activity(Activities::AssessFollowupReviewThreadsActivity,
          { agent_run_id: agent_run_id, thread_ids: thread_ids }, timeout: 180, retry_policy: NO_RETRY)
        resolve_assessed_review_threads(agent_run_id, thread_ids, resolution)
      else
        # Retain the command recorded by pre-#5288 histories. The guard may be
        # removed only after the registry's sunset sweep confirms no history can
        # replay this branch. New histories always take the assessed path above.
        resolve_review_threads(agent_run_id, thread_ids: thread_ids)
      end
    rescue Temporalio::Error::CanceledError
      raise
    rescue => e
      Temporalio::Workflow.logger.warn(
        message: "agent_execution.review_thread_assessment_unavailable",
        agent_run_id: agent_run_id,
        error_class: e.class.name,
        error: e.message
      )
    end

    def resolve_assessed_review_threads(agent_run_id, captured_thread_ids, resolution)
      rationales = string_keyed_hash(resolution[:rationales])
      thread_versions = string_keyed_hash(resolution[:thread_versions])
      return unless valid_review_thread_resolution?(captured_thread_ids, resolution, rationales, thread_versions)

      run_activity(Activities::ResolveReviewThreadsActivity,
        { agent_run_id: agent_run_id,
          thread_ids: resolution[:thread_ids],
          expected_head_sha: resolution[:head_sha],
          rationales: rationales,
          thread_versions: thread_versions }, timeout: 60)
    end

    # thread_ids are String elements of an Array, left untouched by
    # BaseWorkflow#run_activity's deep_symbolize_keys normalization of the
    # activity result, while nested Hash keys are symbolized by that same call.
    # Re-stringify them so the lookups below match thread_id by value rather
    # than by type.
    def string_keyed_hash(value)
      return {} unless value.is_a?(Hash)

      value.transform_keys(&:to_s)
    end

    def valid_review_thread_resolution?(captured_thread_ids, resolution, rationales, thread_versions)
      return false unless resolution.is_a?(Hash) && resolution[:authorized] == true
      return false unless resolution[:head_sha].is_a?(String) && resolution[:head_sha].present?

      thread_ids = resolution[:thread_ids]
      thread_ids.is_a?(Array) && thread_ids.present? && thread_ids.uniq == thread_ids &&
        thread_ids.all? { |thread_id| captured_thread_ids.include?(thread_id) } &&
        thread_ids.all? { |thread_id| rationales[thread_id].is_a?(String) && rationales[thread_id].strip.present? } &&
        thread_ids.all? { |thread_id| ReviewThreads::ContentDigest.valid?(thread_versions[thread_id]) }
    end

    def resolve_review_threads(agent_run_id, thread_ids:)
      run_activity(Activities::ResolveReviewThreadsActivity,
        { agent_run_id: agent_run_id, thread_ids: thread_ids }, timeout: 60)
    rescue Temporalio::Error::CanceledError
      raise
    rescue => e
      Temporalio::Workflow.logger.warn(
        message: "agent_execution.resolve_threads_failed",
        agent_run_id: agent_run_id,
        error_class: e.class.name,
        error: e.message
      )
    end

    def draft_decision_record(agent_run_id)
      run_activity(Activities::DraftDecisionRecordActivity,
        { agent_run_id: agent_run_id }, timeout: 60, retry_policy: NO_RETRY)
    rescue Temporalio::Error::CanceledError
      raise
    rescue => e
      Temporalio::Workflow.logger.warn(
        message: "agent_execution.draft_decision_record_failed",
        agent_run_id: agent_run_id,
        error: e.message,
        error_class: e.class.name
      )
    end

    def capture_screenshots(agent_run_id)
      run_activity(Activities::CaptureScreenshotsActivity,
        { agent_run_id: agent_run_id }, timeout: 900, heartbeat_timeout: DEFAULT_HEARTBEAT_TIMEOUT, retry_policy: NO_RETRY)
    rescue Temporalio::Error::CanceledError
      raise
    rescue => e
      Temporalio::Workflow.logger.warn(
        message: "agent_execution.capture_screenshots_failed",
        agent_run_id: agent_run_id,
        error: e.message,
        error_class: e.class.name
      )
    end

    # Determines whether the container should be retained for diagnostics
    # instead of immediate cleanup. Only retains when:
    #   1. The agent step completed successfully (produced potentially useful work)
    #   2. The workflow failed (there's something to diagnose)
    #   3. The failure is not a known/expected outcome
    def should_retain_container?(agent_step_succeeded, workflow_error)
      return false unless workflow_error

      # PostRunBookkeepingFailed means the agent completed its work but
      # post-run git operations (commit/change-detection) failed. The container
      # likely holds useful artifacts even though agent_step_succeeded is false.
      unless agent_step_succeeded
        return post_run_bookkeeping_failure?(workflow_error)
      end

      # Walk the error cause chain looking for cancellations, known
      # ApplicationError types, and known exception classes.
      # Cancellations can be wrapped (e.g. ActivityError whose cause is
      # CanceledError), so we check at every level rather than only the
      # top-level error.
      current_error = workflow_error
      while current_error
        return false if current_error.is_a?(Temporalio::Error::CanceledError)

        if current_error.is_a?(Temporalio::Error::ApplicationError)
          # For ApplicationError, the underlying exception type is carried in
          # `type`, so compare both known failure *types* and *classes* against it.
          return false if KNOWN_FAILURE_TYPES.include?(current_error.type)
          return false if KNOWN_FAILURE_CLASSES.include?(current_error.type)
        else
          # For non-ApplicationError exceptions, compare against the Ruby class name.
          return false if KNOWN_FAILURE_CLASSES.include?(current_error.class.name)
        end

        break unless current_error.respond_to?(:cause)
        current_error = current_error.cause
      end

      true
    end

    # Checks whether the error (or its cause chain) is a PostRunBookkeepingFailed
    # error, indicating the agent completed work but post-run git operations failed.
    def post_run_bookkeeping_failure?(error)
      current = error
      while current
        if current.is_a?(Temporalio::Error::ApplicationError)
          return true if current.type == Activities::RunAgentActivity::POST_RUN_BOOKKEEPING_ERROR_TYPE
        end
        break unless current.respond_to?(:cause)
        current = current.cause
      end
      false
    end

    # @spec TEMPORAL-ORCHESTRATION-015
    def mark_run_failed(input, preserve_error: false)
      control_route = Temporalio::Workflow.patched("failure-bookkeeping-control-v1")
      routing = control_route ? { task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120 } : {}
      run_activity(Activities::MarkAgentRunFailedActivity, input, timeout: 30, **routing)
    rescue Temporalio::Error::ActivityError, Temporalio::Error::CanceledError => error
      raise unless control_route && preserve_error

      raise_if_canceled!(error)
      Temporalio::Workflow.logger.warn(
        message: "agent_execution.failure_bookkeeping_unavailable",
        agent_run_id: input[:agent_run_id],
        error_class: error.class.name
      )
    end

    # Design: The activity performs a single health check per invocation and
    # raises a retryable ProxyUnhealthy error when the proxy is down. Temporal
    # manages backoff/retry via PROXY_HEALTH_RETRY_POLICY (5s → 30s cap),
    # keeping the activity worker thread free between attempts. When the
    # schedule_to_close_timeout expires, classify the recorded observation.
    # New histories use control capacity; unpatched histories preserve their
    # original routing and ProxyUnavailable conversion.
    # @spec TEMPORAL-ORCHESTRATION-014
    def ensure_proxy_healthy(agent_run_id)
      control_route = Temporalio::Workflow.patched("proxy-health-control-routing-v1")
      routing = control_route ? { task_queue: Paid::POLL_TASK_QUEUE } : {}
      run_activity(Activities::CheckProxyHealthActivity,
        { agent_run_id: agent_run_id },
        start_to_close_timeout: 30,
        schedule_to_close_timeout: PROXY_HEALTH_TIMEOUT,
        retry_policy: PROXY_HEALTH_RETRY_POLICY, **routing)
    rescue Temporalio::Error::ActivityError => error
      raise unless error.cause.is_a?(Temporalio::Error::TimeoutError)

      if control_route
        type, explanation = proxy_health_timeout_details(error)
        raise Temporalio::Error::ApplicationError.new(
          "#{explanation} within #{PROXY_HEALTH_TIMEOUT}s",
          type:, non_retryable: true)
      end

      raise Temporalio::Error::ApplicationError.new(
        "Credential proxy unavailable after #{PROXY_HEALTH_TIMEOUT}s",
        type: "ProxyUnavailable",
        non_retryable: true
      )
    end

    def proxy_health_timeout_details(error)
      timeout_type = error.cause.type
      types = Temporalio::Error::TimeoutError::TimeoutType
      if timeout_type == types::SCHEDULE_TO_START
        [ "ProxyHealthSchedulingUnavailable", "Proxy health check could not obtain worker execution" ]
      elsif timeout_type == types::START_TO_CLOSE || timeout_type == types::HEARTBEAT
        [ "ProxyHealthExecutionTimedOut", "Proxy health activity did not complete; endpoint availability is unknown" ]
      elsif proxy_reported_unhealthy?(error)
        [ "ProxyHealthUnhealthy", "Proxy health recovery exhausted after an observed unhealthy endpoint" ]
      else
        [ "ProxyHealthRecoveryExhausted", "Proxy health recovery exhausted without an observed endpoint verdict" ]
      end
    end

    def proxy_reported_unhealthy?(error)
      while error
        return true if error.is_a?(Temporalio::Error::ApplicationError) && error.type == "ProxyUnhealthy"

        error = error.respond_to?(:cause) ? error.cause : nil
      end
      false
    end

    # Creates a cross-repo upstream/downstream issue pair:
    # 1. Create the upstream issue in the target repo
    # 2. Create the downstream issue in the current project's repo with
    #    a dependency declaration referencing the upstream issue
    #
    # If the upstream issue is created but the downstream fails, the run
    # is marked failed with the upstream issue recorded in cross_repo_issues
    # so the partial result is visible in the UI.
    def create_cross_repo_issue_pair(agent_run_id, plan)
      # Step 1: Create upstream issue in the target repo
      upstream_result = run_activity(Activities::CreateUpstreamIssueActivity,
        { agent_run_id: agent_run_id,
          target_repo: plan[:target_repo],
          title: plan[:upstream_title],
          body: plan[:upstream_body] },
        timeout: 60, retry_policy: NO_RETRY)

      # Step 2: Create downstream issue with dependency on upstream
      upstream_ref = {
        target_repo: upstream_result[:target_repo],
        issue_number: upstream_result[:issue_number],
        issue_url: upstream_result[:issue_url]
      }

      run_activity(Activities::CreateGithubIssueActivity,
        { agent_run_id: agent_run_id,
          upstream_issue: upstream_ref,
          body_override: plan[:downstream_body] },
        timeout: 120, retry_policy: NO_RETRY)
    end

    # Creates multiple issues from a decomposition plan with dependency
    # declarations wired between them. Uses a longer timeout to accommodate
    # multiple GitHub API calls (one per issue plus the parent update).
    def create_multiple_issues(agent_run_id, plan) # @spec ISSUE-TREE-003
      run_activity(Activities::CreateMultipleIssuesActivity,
        { agent_run_id: agent_run_id,
          tasks: plan[:tasks],
          parent_issue_number: plan[:parent_issue_number],
          plan_revision: plan[:plan_revision] },
        timeout: 300, retry_policy: NO_RETRY)
    end

    def request_project_resync(project_id)
      handle = Temporalio::Workflow.external_workflow_handle("github-poll-#{project_id}")
      handle.signal("request_sync")
    rescue => e
      Temporalio::Workflow.logger.warn(
        message: "agent_execution.resync_signal_failed",
        project_id: project_id,
        error: e.message
      )
    end

    # Chains a completed create_feature run into a lid_planning run when the
    # project is LID-enabled (RDR-053 Phase 4). The lid_planning run receives
    # the RDR as a named plan-doc reference so it can convert the RDR's
    # authored sections into LID artifacts (HLD/LLD/EARS).
    #
    # Best-effort: failures are logged but do not fail the parent
    # create_feature run.
    def chain_lid_planning(agent_run_id, pr_result)
      plan_doc_source = pr_result[:pull_request_url] || "PR ##{pr_result[:pull_request_number]}"

      run_activity(Activities::ChainLidPlanningActivity,
        { agent_run_id: agent_run_id,
          plan_doc_source: plan_doc_source },
        timeout: 30, retry_policy: NO_RETRY)
    rescue Temporalio::Error::CanceledError
      raise
    rescue => e
      Temporalio::Workflow.logger.warn(
        message: "agent_execution.lid_planning_chain_failed",
        agent_run_id: agent_run_id,
        error: e.message,
        error_class: e.class.name
      )
    end
  end
end
