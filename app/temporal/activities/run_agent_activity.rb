# frozen_string_literal: true

require "shellwords"

module Activities
  class RunAgentActivity < BaseActivity
    activity_name "RunAgent"

    include Containers::QualityHooks

    # Returns true if the given runner key can be executed inside the
    # container. Replaces the former AGENT_COMMANDS.key? check. Container
    # executability is gated by RunnerSupport::CONTAINER_EXECUTABLE_PROVIDER_KEYS
    # — runners not in that set are filtered out upstream (UserSetting,
    # ProvidersController) before reaching runner_order.
    def self.container_executable?(runner_key)
      key = AGENT_TYPE_TO_RUNNER.fetch(runner_key, runner_key)
      RunnerSupport.container_executable_runner_key?(key)
    end

    # Maps agent_type values to their canonical settings runner name.
    # Some agent types (e.g., "claude_code") share the same underlying runner as
    # a settings-level name ("claude"), so they should be deduplicated during fallback.
    AGENT_TYPE_TO_RUNNER = {
      "claude_code" => "claude"
    }.freeze

    # No-op executor for runner instances used only for response parsing.
    NULL_EXECUTOR = Object.new.tap do |obj|
      obj.define_singleton_method(:execute) { |*, **| raise "NULL_EXECUTOR: not meant for execution" }
    end.freeze

    # Patterns that indicate a rate limit or quota error from runner output.
    RATE_LIMIT_PATTERNS = [
      /rate.?limit/i,
      /too many requests/i,
      /(?:\bHTTP[\/\s]*429\b|status[:\s]*429\b)/i,
      /quota exceeded/i,
      /free tier limit reached/i,
      /free model usage limit reached/i,
      /(?:you'?ve|you have)\s+hit\s+your\s+limit/i,
      /exhausted\s+your\s+capacity/i,
      /exhausted.*capacity/i, # intentionally loose — only used for exit-code failures, not timeout reclassification

      /(?:server|system)\s+(?:at\s+)?capacity/i,
      /(?:server|api|service)\s+overloaded/i,
      /out of (?:extra )?usage/i,
      /usage limit/i
    ].freeze

    # Timeout reclassification is intentionally stricter than generic
    # execution-failure classification because streamed stdout/stderr can
    # contain ordinary agent prose that mentions rate limiting.
    # "too many requests" is only matched when accompanied by HTTP 429 or
    # status code context to avoid false positives from conversational text.
    #
    # Note: bare "usage limit" (without exceeded/reached/hit) is deliberately
    # excluded here — it matches RATE_LIMIT_PATTERNS for exit-code failures
    # but is too loose for timeout reclassification where the output may
    # contain conversational text.
    TIMEOUT_RATE_LIMIT_PATTERNS = [
      /\bHTTP\s?429\b/i,
      /\b429\b.*\btoo many requests\b/i,
      /\btoo many requests\b.*\b429\b/i,
      /\bstatus[:\s]*429\b/i,
      /quota exceeded/i,
      /free tier limit reached/i,
      /free model usage limit reached/i,
      /(?:rate.?limit|usage limit) +(?:exceeded|reached|hit)/i,
      /(?:you'?ve|you have) +hit +your +limit/i,
      /exhausted(?: +your)? +capacity/i,
      /out of (?:extra )?usage/i
    ].freeze

    # Maximum number of log rows to inspect when reclassifying a timeout.
    # Caps memory and DB load on long-running, verbose agent attempts.
    TIMEOUT_RATE_LIMIT_LOG_LIMIT = 200

    # Default timeouts used when per-user settings are unavailable.
    # Runtime code resolves per-user values via UserSetting.
    DEFAULT_ISSUE_GOAL_TIMEOUT = 600        # 10 minutes wall clock
    DEFAULT_ISSUE_GOAL_IDLE_TIMEOUT = 120   # 2 minutes without output = stuck
    DEFAULT_REVIEW_GOAL_IDLE_TIMEOUT = 300  # 5 minutes without output = stuck
    # Fallback idle timeout for create_pr with unknown runners; known runners
    # use CREATE_PR_RUNNER_IDLE_TIMEOUTS instead.
    DEFAULT_CREATE_PR_IDLE_TIMEOUT = 360   # 6 minutes without output = stuck (legacy fallback)
    DEFAULT_AGENT_STARTUP_TIMEOUT = 360    # 6 minutes without first output = stuck

    # Per-runner startup timeouts for create_pr goals, tuned from observed data.
    # Completed run p90s: claude_code 28.5m, codex 42.6m, kilocode 38.7m,
    # opencode 48.2m, pi 48.2m. Startup timeout must be long enough for the
    # runner to produce first output on complex tasks.
    #
    # Only applied for create_pr goals where the data supports longer windows.
    # Other goals (review, issue) retain the original idle-timeout-based
    # startup behavior since they have not shown the same timeout pathology.
    # Keyed by canonical runner_key (matching Runner#runner_key / AGENT_TYPE_TO_RUNNER
    # values) so lookups work for both primary and fallback runners without aliases.
    CREATE_PR_RUNNER_STARTUP_TIMEOUTS = {
      "claude"      => 1800, # 30 min — p90 of completed is 28.5 min
      "codex"       => 2700, # 45 min — p90 of completed is 42.6 min
      "kilocode"    => 2400, # 40 min — p90 of completed is 38.7 min
      "opencode"    => 3000, # 50 min — p90 of completed is 48.2 min
      "pi"          => 3000  # 50 min — p90 of completed is 48.2 min
    }.freeze

    # Per-runner idle timeouts for create_pr goals, tuned from observed gap
    # patterns in completed runs. 298 runs were terminated after an average of
    # 31.8 minutes of productive work because the 6-minute default was too
    # aggressive for complex tasks with irregular output bursts.
    #
    # Claude uses reliable per-tool heartbeats — effective idle timeout equals
    # the base value. Codex uses coarse heartbeats (3x multiplier applied by
    # HeartbeatSetup), so the 15-min base yields a 45-min effective window on
    # a first attempt and 67.5 min on a subsequent attempt (see
    # RETRY_IDLE_TIMEOUT_MULTIPLIER). Other providers use upstream harness
    # heartbeat integration.
    CREATE_PR_RUNNER_IDLE_TIMEOUTS = {
      "claude_code" => 600,  # 10 min — reliable per-tool heartbeat, effective 10 min
      "codex"       => 900,  # 15 min base — coarse 3x multiplier, effective 45 min (67.5 min on retry)
      "kilocode"    => 600,  # 10 min
      "opencode"    => 600,  # 10 min
      "pi"          => 600   # 10 min
    }.freeze

    # Multiplier applied to the per-runner base idle timeout on a subsequent
    # runner attempt, granting 50% more idle tolerance to accommodate tasks
    # with irregular output patterns after the run has had a prior attempt.
    # Only applies to the per-runner tuned defaults; explicit user custom
    # values are honored verbatim with no escalation.
    RETRY_IDLE_TIMEOUT_MULTIPLIER = 1.5

    PREFLIGHT_TIMEOUT_SECONDS = 10
    # Shared CLI smoke allowance; retain the existing runner-form constant.
    # @spec RUNNER-FALLBACK-020
    DIRECT_OUTBOUND_PREFLIGHT_TIMEOUT_SECONDS = 60
    PREFLIGHT_TIMEOUT_CIRCUIT_BREAKER_THRESHOLD = 3
    # Backoff applied to a runner whose credit/quota is exhausted. Long
    # enough that we don't re-attempt every minute, short enough that a
    # top-up takes effect within the hour. Notification fires at the
    # RunnerQuotaExhausted WARNING_THRESHOLD (15 min) so the user is
    # alerted before the backoff fully elapses.
    INSUFFICIENT_CREDITS_BACKOFF = 1.hour
    SUBSCRIPTION_USAGE_LIMIT_BACKOFF = 30.minutes
    CREDENTIAL_LEASE_RETRY_DELAY = 30.seconds
    CHANGE_DETECTION_MAX_ATTEMPTS = 3
    CHANGE_DETECTION_RETRY_BACKOFF = 0.25
    POST_RUN_BOOKKEEPING_ERROR_TYPE = "PostRunBookkeepingFailed"
    PRE_START_RELEASE_CONDITION = "Verify container repair before normal admission"

    def self.runner_order(agent_type:, fallback_enabled:, fallback_runners:)
      return [ agent_type ].select { |p| container_executable?(p) } unless fallback_enabled

      canonical = AGENT_TYPE_TO_RUNNER.fetch(agent_type, agent_type)
      runners = [ agent_type ]
      seen = Set.new([ canonical ])

      Array(fallback_runners).each do |fallback|
        fallback_canonical = AGENT_TYPE_TO_RUNNER.fetch(fallback, fallback)
        next if seen.include?(fallback_canonical)

        seen << fallback_canonical
        runners << fallback
      end

      runners.select { |p| container_executable?(p) }
    end

    def self.runner_attempt_count(agent_type:, fallback_enabled:, fallback_runners:)
      runner_order(
        agent_type: agent_type,
        fallback_enabled: fallback_enabled,
        fallback_runners: fallback_runners
      ).size
    end

    def execute(input)
      agent_run_id = input[:agent_run_id]
      agent_run = AgentRun.find(agent_run_id)
      ensure_execution_admission!(agent_run)
      track_phase(agent_run_id: agent_run_id, phase_key: "run_agent", phase_group: "agent", agent_run: agent_run) do
        prompt = begin
          agent_run.effective_prompt
        rescue Prompts::BuildForIssue::UntrustedIssueError => error
          raise Temporalio::Error::ApplicationError.new(
            error.message,
            type: "UntrustedIssue",
            non_retryable: true
          )
        rescue PromptAssembly::BuildIssuePrompt::AlertResolvedError => error
          raise Temporalio::Error::ApplicationError.new(
            error.message,
            type: "CodeScanningAlertResolved",
            non_retryable: true
          )
        rescue PromptAssembly::BuildIssuePrompt::AlertEvidenceError => error
          # @spec GITHUB-SYNC-019
          raise Temporalio::Error::ApplicationError.new(
            error.message,
            type: "CodeScanningEvidenceUnavailable",
            non_retryable: !error.retryable?
          )
        end

        unless prompt
          raise Temporalio::Error::ApplicationError.new(
            "No prompt available for agent run", type: "MissingPrompt", non_retryable: true
          )
        end

        user_settings = resolve_user_settings(agent_run)
        snapshot_bound_runner_zdr_requirement!(agent_run)
        @model_recoveries = {}
        @resolved_tier_model_cache = {}
        @issue_runner_retry_cap_exhausted = false
        @issue_runner_retry_capped_keys = nil
        runners = build_runner_order(agent_run, user_settings)
        # Explicit per-run requests route by the exact pinned model, not a
        # catalog tier, so the tier-empty fast-fail below must not apply to
        # them — each candidate revalidates the pin instead. @spec RUNNER-FALLBACK-024
        requested_tier = agent_run.explicit_model_request? ? nil : requested_tier_for(agent_run)
        # The retry-cap exhaustion path fails through the shared all-runners-
        # exhausted handling below with its own error type; only tier
        # capability empties the order here.
        # @spec RUNNER-FALLBACK-011
        if requested_tier.present? && runners.empty? && !@issue_runner_retry_cap_exhausted
          # A tier filter that dropped every candidate means feasibility
          # drifted after the enqueue-time check in CreateAgentRunActivity
          # passed (runner deleted, model deactivated) — surfaced as a
          # distinct error type so operators can tell "was feasible,
          # drifted" from "never feasible" (#4093).
          drifted = @tier_filter_emptied_order || false
          error_message = if drifted
            "No runner supports tier #{requested_tier} (tier capability changed after the run was queued)"
          else
            "No runner supports tier #{requested_tier}"
          end
          agent_run.fail!(error: error_message) unless agent_run.finished?
          abandon_issue_due_to_tier_dispatch_failures(agent_run, requested_tier)

          raise Temporalio::Error::ApplicationError.new(
            error_message,
            type: drifted ? "TierCapabilityDrifted" : "NoTierCapableRunner",
            non_retryable: true
          )
        end
        runner_states = load_runner_state_cache(user_settings.user, runners)

        pre_agent_sha = nil
        last_error = nil
        last_attempted_label = nil
        timeout_error = nil
        credential_retry_at = nil
        rate_limit_reset_at = nil
        rate_limit_kinds = []
        skipped_rate_limited_count = 0
        skipped_circuit_open_count = 0

        max_execution_seconds = resolve_max_execution_seconds(agent_run, user_settings)

        index = 0
        while index < runners.length
          runner_candidate = runners[index]
          # Check if the project's execution time limit has been exceeded
          if max_execution_seconds && agent_run.started_at && (Time.current - agent_run.started_at).to_i >= max_execution_seconds
            violation_result = Guardrails::ViolationHandler.call(
              agent_run: agent_run,
              violation_type: "time_limit",
              details: "Execution time limit of #{max_execution_seconds}s exceeded",
              metrics: { max_execution_seconds: max_execution_seconds, elapsed_seconds: (Time.current - agent_run.started_at).to_i }
            )
            return paused_result(agent_run_id) if violation_result.paused? || agent_run.paused?

            timeout_error = "Execution time limit of #{max_execution_seconds}s exceeded"
            break
          end

          # Skip routing keys whose runner entry has been deleted — attempting
          # execution would fail with "Unsupported runner" and leak internal
          # identifiers in user-visible error messages.
          if Runner.routing_key?(runner_candidate) && runner_entry_for(runner_candidate, user_settings.user).nil?
            agent_run.record_runner_attempt("Deleted runner entry", success: false, error_type: "unavailable")
            index += 1
            next
          end

          runner = runner_command_key(runner_candidate, agent_run, user_settings.user)
          attempt_label = runner_attempt_label(runner_candidate, agent_run, user_settings.user)

          # @spec RUNNER-USAGE-004 — usage permissions are necessary conditions
          # at attempt time: a pinned routing key or a fallback order built
          # before the runner was disabled for agent runs must not bypass the
          # flag (#3974).
          runner_entry = runner_entry_for(runner_candidate, user_settings.user)
          if runner_entry && !runner_entry.enabled_for_agent_runs?
            agent_run.record_runner_attempt(
              attempt_label,
              success: false,
              error_type: "unavailable",
              error_message: "Skipped because runner is disabled for agent runs"
            )
            index += 1
            next
          end

          if claude_renewal_failed?(agent_run, runner, runner_entry)
            agent_run.record_runner_attempt(attempt_label, success: false, error_type: "unavailable",
              error_message: "Managed Claude renewal failed during provisioning")
            last_attempted_label = attempt_label
            last_error = "auth_expired"
            index += 1
            next
          end

          runner_state_name = state_key_for(runner_candidate, runner, user_settings.user)
          resolved_model = resolve_tier_model_for(runner_candidate, agent_run, user_settings.user)
          if resolved_model&.failure?
            if direct_outbound_runner?(runner_candidate, user_settings.user) && !agent_run.explicit_model_request?
              # Direct-outbound runners run their own configured model regardless of
              # the requested tier, so a tier-resolution failure is not fatal for
              # them — treat it as no resolved model and proceed to the attempt.
              resolved_model = nil
            else
              logger.warn(
                message: "agent_execution.tier_model_resolution_failed",
                agent_run_id: agent_run.id,
                runner: attempt_label,
                tier: requested_tier,
                error: resolved_model.error
              )
              agent_run.record_runner_attempt(attempt_label, success: false,
                error_type: "configuration_error", error_message: resolved_model.error)
              index += 1
              next
            end
          end

          resolved_run_info = resolved_model_info_for(resolved_model).merge(
            attempt_request_info(agent_run, runner_candidate, user_settings.user)
          )
          heartbeat("runner_attempt", runner, index)

          # Skip unavailable runners, tracking rate-limited skips separately
          if runner_unavailable?(user_settings, runner_state_name, runner_states)
            state = runner_states[runner_state_name]
            error_type = state&.rate_limited? ? "rate_limited" : "unavailable"
            if error_type == "rate_limited"
              skipped_rate_limited_count += 1
              rate_limit_kinds << state.rate_limit_kind&.to_sym
            end
            skipped_circuit_open_count += 1 if error_type == "unavailable" && state&.circuit_open?
            error_message = if error_type == "rate_limited" && state&.rate_limited_until.present?
              "Skipped due to cached rate limit until #{state.rate_limited_until.iso8601}"
            elsif error_type == "unavailable" && state&.circuit_open?
              "Skipped because runner circuit is open"
            end
            agent_run.record_runner_attempt(
              attempt_label,
              success: false,
              error_type: error_type,
              error_message: error_message,
              **resolved_run_info
            )
            index += 1
            next
          end

          # Log runner switch when we have a previous actually-attempted runner.
          # Use attempt_label (per-entry identifier) so entries sharing the same
          # command key (e.g. two OpenCode API-key entries) are distinguishable.
          if last_attempted_label
            agent_run.log_runner_switch!(last_attempted_label, attempt_label, last_error || "fallback")
          end

          begin
            attempt_finished = false
            last_attempted_label = attempt_label
            attempt_started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            resolved_model = resolve_tier_model_for(runner_candidate, agent_run, user_settings.user)
            resolved_run_info = resolved_model_info_for(resolved_model).merge(
              attempt_request_info(agent_run, runner_candidate, user_settings.user)
            ).merge(
              attempt_request_identity(agent_run, runner_candidate, user_settings.user)
            )
            entry = resolved_runner_for(runner_candidate, user_settings.user)
            if entry.persisted? && Runners::VerifiedModels.new(entry).rejected?(resolved_model&.model_id)
              raise RunnerModelRejectedError.new("Previously rejected model #{resolved_model.model_id}", model_id: resolved_model.model_id)
            end
            runner_result = run_agent_with_runner(agent_run, runner_candidate, prompt, user_settings)
            attempt_duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - attempt_started_at).round(1)
            pre_agent_sha = runner_result.fetch(:pre_agent_sha)

            # Success - heartbeat and record final runner
            heartbeat("runner_completed", runner)
            record_runner_success(user_settings, runner_state_name, runner_states)
            agent_run.record_runner_attempt(attempt_label, success: true, duration_seconds: attempt_duration,
              output_chars: runner_result[:output_chars],
              execution_kind: AgentRun::MAIN_AGENT_EXECUTION_KIND,
              **resolved_run_info.merge(runner_result.fetch(:harness_identity, {})))
            agent_run.record_review_execution_diagnostic!(
              selected_execution_route: attempt_label,
              agent_result_category: "completed"
            )
            # Persist the routing key so multiple entries sharing the same
            # runner_key (e.g. several OpenCode API-key entries with
            # different models) remain distinguishable in UI and retry logic.
            agent_run.update!(final_runner: attempt_label)

            # A successful non-PR attempt made progress on the issue. PR runs
            # retain the hold until publication completes successfully.
            # Clearing also resets the per-provider failure window (see
            # Issue#clear_runner_retry_abandonment!): prior failures that
            # tripped the cap no longer count toward it, so the next dispatch
            # starts from a clean slate instead of instantly re-capping and
            # re-abandoning the issue (#4092).
            clear_issue_runner_retry_abandonment(agent_run)

            # Skip git post-processing for runs that have nothing to commit:
            #   - Goals that never clone a repo (they only interact via the
            #     GitHub API proxy — no git repo exists).
            #   - enhance_issue DOES clone (the workspace mount is :rw so the
            #     platform can populate /workspace for inspection), but the
            #     workflow is comment-only: it never commits, pushes, or opens
            #     a PR. Skipping here keeps the run from spuriously reporting
            #     file changes or attempting to commit.
            #
            # Keep heartbeats flowing during post-run bookkeeping too. By the
            # time we reach this block the runner may already have posted a PR
            # review/comment, so a long-running git operation here can otherwise
            # leave the AgentRun stuck in "running" until stale-run cleanup.
            #
            # Do not run infinite-loop detection here: the agent is no longer
            # producing output, so re-scanning the same stdout snapshots during
            # git bookkeeping can falsely classify a successful run as looping.
            bookkeeping_result = with_periodic_heartbeat(
              "post_run_bookkeeping",
              runner,
              agent_run: agent_run,
              on_cancellation: -> { runner_result.fetch(:execution_environment).stop_container(force: true) }
            ) do
              # Evaluate pre-commit requirements against the working directory
              # before committing, so blocking failures prevent commits.
              # Review and audit goals retain their own validation, without
              # coding delivery hooks or automatic commits after assessment.
              # @spec LAYERED-VERIFY-010 LAYERED-VERIFY-024 QUALITY-LOOPS-011
              if agent_run.repo_cloned? && !agent_run.goal.in?(%w[enhance_issue review layered_verification_audit])
                record_verification_result(
                  agent_run,
                  fallback_result: runner_result[:verification_fallback_result],
                  execution_environment: runner_result.fetch(:execution_environment)
                )
                pre_commit_result = evaluate_pre_commit_requirements(agent_run)
                if pre_commit_result[:blocking]
                  agent_run.log!("system", "Blocked by failing pre-commit requirements",
                    metadata: { pre_commit_results: pre_commit_result[:results] })
                  next {
                    early_return: {
                      agent_run_id: agent_run_id,
                      success: false,
                      has_changes: check_for_changes(agent_run, pre_agent_sha),
                      output_present: runner_result.fetch(:output_present),
                      final_runner: attempt_label,
                      error: "pre_commit_requirements_failed"
                    }
                  }
                end

                # Maintenance runs are report-only. Preserve workspace changes
                # for change detection so the workflow can fail the run without
                # creating a commit from a write-boundary violation.
                # @spec MAINT-020
                commit_uncommitted_changes(agent_run) unless agent_run.maintenance_goal?
              end

              {
                has_changes: agent_run.repo_cloned? && !agent_run.enhance_issue_goal? ?
                  check_for_changes(agent_run, pre_agent_sha) :
                  false
              }
            end

            attempt_finished = true
            return bookkeeping_result[:early_return] if bookkeeping_result[:early_return]

            has_changes = bookkeeping_result.fetch(:has_changes)

            if !has_changes && !runner_result.fetch(:output_present)
              agent_run.log!("system", "Runner completed with no output and no changes")
            end

            return {
              agent_run_id: agent_run_id,
              success: true,
              has_changes: has_changes,
              output_present: runner_result.fetch(:output_present),
              review_threads_already_addressed: runner_result.fetch(:review_threads_already_addressed, false),
              final_runner: attempt_label
            }
          # @spec RUNNER-FALLBACK-017
          rescue Containers::Provision::ManagedCredentialBusyError => e
            last_error = "credential_busy"
            credential_retry_at = CREDENTIAL_LEASE_RETRY_DELAY.from_now
            attempt_duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - attempt_started_at).round(1)
            agent_run.record_runner_attempt(
              attempt_label,
              success: false,
              error_type: "credential_busy",
              error_message: e.message,
              duration_seconds: attempt_duration,
              **resolved_run_info
            )
            logger.info(message: "agent_execution.credential_busy", runner: runner,
              agent_run_id: agent_run.id, duration_seconds: attempt_duration)
            break if agent_run.reload.finished? || agent_run.paused?
          rescue RunnerRateLimitError => e
            last_error = "rate_limited"
            rate_limit_kinds << e.limit_kind
            attempt_duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - attempt_started_at).round(1)
            rate_limit_reset_at = [ rate_limit_reset_at, e.reset_at ].compact.min
            persist_rate_limit(user_settings, runner_state_name, runner_states, e.reset_at, limit_kind: e.limit_kind)
            agent_run.record_runner_attempt(
              attempt_label,
              success: false,
              error_type: "rate_limited",
              error_message: e.message,
              duration_seconds: attempt_duration,
              diagnostics: rate_limit_diagnostics(e),
              **attempt_run_info(resolved_run_info, e)
            )
            logger.info(message: "agent_execution.rate_limited", runner: runner, agent_run_id: agent_run.id, duration_seconds: attempt_duration)
            if container_unavailable_for_fallback?(agent_run)
              # Peek at rate-limit fallback candidates without consuming them so
              # insert_rate_limit_fallbacks! can still insert after recovery.
              remaining_after_rate_limit_insertion = runners[(index + 1)..].to_a +
                peek_rate_limit_fallback_candidates(runner_candidate, runner, runners)

              break unless recover_container_for_fallback!(
                agent_run: agent_run,
                runner: runner,
                error_type: "rate_limited",
                error_message: e.message,
                fallback_remaining: remaining_after_rate_limit_insertion
              )
            end
            insert_rate_limit_fallbacks!(
              runners: runners,
              index: index,
              runner_candidate: runner_candidate,
              runner: runner,
              agent_run: agent_run
            )
          rescue InfiniteLoopError => e
            last_error = "infinite_loop"
            attempt_duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - attempt_started_at).round(1)
            if cancelled_by_cleanup?(agent_run)
              record_cleanup_cancelled_attempt(agent_run, attempt_label, runner, e, resolved_run_info: resolved_run_info)
              break
            end
            record_runner_failure(user_settings, runner_state_name, runner_states)
            agent_run.record_runner_attempt(
              attempt_label,
              success: false,
              error_type: "infinite_loop",
              error_message: e.message,
              duration_seconds: attempt_duration,
              **resolved_run_info
            )
            logger.warn(message: "agent_execution.infinite_loop_detected", agent_run_id: agent_run.id, reason: e.message, duration_seconds: attempt_duration)

            result = Guardrails::ViolationHandler.call(
              agent_run: agent_run,
              violation_type: "loop_detected",
              details: e.message,
              metrics: { detection_reason: e.message }
            )
            return paused_result(agent_run_id) if result.paused? || agent_run.paused?

            agent_run.fail!(error: "Infinite loop detected: #{e.message}") unless agent_run.finished?

            raise Temporalio::Error::ApplicationError.new(
              "Infinite loop detected: #{e.message}",
              type: "InfiniteLoopDetected",
              non_retryable: true
            )
          rescue RunnerTimeoutError => e
            last_error = "timeout"
            attempt_duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - attempt_started_at).round(1)
            timeout_error ||= e.message
            if cancelled_by_cleanup?(agent_run)
              record_cleanup_cancelled_attempt(agent_run, attempt_label, runner, e, resolved_run_info: resolved_run_info)
              break
            end
            record_runner_failure(user_settings, runner_state_name, runner_states)
            agent_run.record_runner_attempt(
              attempt_label,
              success: false,
              error_type: "timeout",
              error_message: e.message,
              duration_seconds: attempt_duration,
              output_chars: e.output_chars,
              execution_kind: AgentRun::MAIN_AGENT_EXECUTION_KIND,
              diagnostics: e.diagnostics,
              **resolved_run_info
            )
            logger.warn(message: "agent_execution.runner_timeout", runner: runner, agent_run_id: agent_run.id, error: e.message, duration_seconds: attempt_duration)
            if container_unavailable_for_fallback?(agent_run)
              # Peek without consuming so future rate-limit fallback insertion
              # is not affected by this timeout recovery check.
              remaining_after_rate_limit_insertion = runners[(index + 1)..].to_a +
                peek_rate_limit_fallback_candidates(runner_candidate, runner, runners)

              break unless recover_container_for_fallback!(
                agent_run: agent_run,
                runner: runner,
                error_type: "timeout",
                error_message: e.message,
                fallback_remaining: remaining_after_rate_limit_insertion
              )
            end
            # Fall through to next runner instead of breaking — per-runner
            # timeout should not fail the entire run when fallback runners
            # are available. Only break when max_execution_seconds is exceeded
            # (checked at the top of the loop).
          rescue PreflightTimeoutError => e
            last_error = "error"
            attempt_duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - attempt_started_at).round(1)
            if cancelled_by_cleanup?(agent_run)
              record_cleanup_cancelled_attempt(agent_run, attempt_label, runner, e, resolved_run_info: resolved_run_info)
              break
            end
            record_runner_failure(
              user_settings,
              runner_state_name,
              runner_states,
              threshold: preflight_timeout_failure_threshold(user_settings),
              half_open_failure_threshold: 1
            )
            agent_run.record_runner_attempt(
              attempt_label,
              success: false,
              error_type: "preflight_timeout",
              error_message: e.message,
              duration_seconds: attempt_duration,
              diagnostics: e.diagnostics,
              **resolved_run_info
            )
            logger.warn(
              message: "agent_execution.preflight_timeout",
              runner: runner,
              agent_run_id: agent_run.id,
              error: e.message,
              duration_seconds: attempt_duration
            )
            fallback_remaining = eligible_fallback_candidates(
              runners[(index + 1)..].to_a,
              agent_run: agent_run,
              user_settings: user_settings,
              runner_states: runner_states
            )
            break if fallback_remaining.blank?

            if e.diagnostics[:container_stop_requested] == true || container_unavailable_for_fallback?(agent_run)
              break unless recover_container_for_fallback!(
                agent_run: agent_run,
                runner: runner,
                error_type: "preflight_timeout",
                error_message: e.message,
                fallback_remaining: fallback_remaining
              )
            end
          rescue RunnerAuthExpiredError => e
            last_error = "auth_expired"
            attempt_duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - attempt_started_at).round(1)
            if cancelled_by_cleanup?(agent_run)
              record_cleanup_cancelled_attempt(agent_run, attempt_label, runner, e, resolved_run_info: resolved_run_info)
              break
            end
            agent_run.record_runner_attempt(
              attempt_label,
              success: false,
              error_type: "auth_expired",
              error_message: e.message,
              duration_seconds: attempt_duration,
              diagnostics: e.diagnostics,
              **attempt_run_info(resolved_run_info, e)
            )
            logger.warn(message: "agent_execution.auth_expired", runner: runner, agent_run_id: agent_run.id, error: e.message, duration_seconds: attempt_duration)
            fallback_remaining = runners[(index + 1)..].to_a
            if e.is_a?(PreflightAuthExpiredError) && eligible_fallback_candidates(
              fallback_remaining, agent_run: agent_run, user_settings: user_settings, runner_states: runner_states
            ).any?
              # Only the preflight failed. The workspace is still safe to reuse.
              if container_unavailable_for_fallback?(agent_run)
                break unless recover_container_for_fallback!(
                  agent_run: agent_run, runner: runner, error_type: last_error,
                  error_message: e.message, fallback_remaining: fallback_remaining
                )
              end
            else
              auth_runner = RunnerSupport.runner_key_for_agent_type(e.runner)
              agent_run.auth_expire!(error: e.message, runner_key: RunnerSupport.harness_runner_key_for(auth_runner))
              break
            end
          rescue RunnerInfraExecutionError => e
            last_error = "error"
            attempt_duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - attempt_started_at).round(1)
            if cancelled_by_cleanup?(agent_run)
              record_cleanup_cancelled_attempt(agent_run, attempt_label, runner, e, resolved_run_info: resolved_run_info)
              break
            end
            return paused_result(agent_run_id) if agent_run.paused?

            pre_start = e.is_a?(PreStartInfrastructureError)
            diagnostics = e.diagnostics
            if pre_start
              diagnostics = diagnostics.merge(stage: "pre_start", container_id: agent_run.container_id,
                inspection_status: diagnostics.fetch(:inspection_status, "unavailable"),
                release_condition: PRE_START_RELEASE_CONDITION).compact
            end
            agent_run.record_runner_attempt(
              attempt_label,
              success: false,
              error_type: pre_start ? "infrastructure" : "error",
              error_message: e.message,
              duration_seconds: attempt_duration,
              diagnostics: diagnostics,
              **attempt_run_info(resolved_run_info, e)
            )
            fail_pre_start!(agent_run, attempt_label) if pre_start
            logger.warn(
              message: "agent_execution.runner_infra_failure",
              runner: runner,
              agent_run_id: agent_run.id,
              error: e.message,
              duration_seconds: attempt_duration
            )

            # A dead/unavailable container would poison the next runner too.
            # Re-provision fresh infra before falling through; break when no
            # fallback remains so the run fails cleanly without burning the
            # remaining runners against a container that no longer exists.
            if container_unavailable_for_fallback?(agent_run)
              break unless recover_container_for_fallback!(
                agent_run: agent_run,
                runner: runner,
                error_type: "error",
                error_message: e.message,
                fallback_remaining: runners[(index + 1)..].to_a
              )
            end
          rescue RunnerModelRejectedError => e
            last_error = "configuration_error"
            attempt_duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - attempt_started_at).round(1)
            logger.error(
              message: "agent_execution.model_rejected",
              runner: runner,
              agent_run_id: agent_run.id,
              error: e.message,
              duration_seconds: attempt_duration
            )
            agent_run.record_runner_attempt(
              attempt_label,
              success: false,
              error_type: "configuration_error",
              error_message: e.message,
              duration_seconds: attempt_duration,
              **attempt_run_info(resolved_run_info, e)
            )
            if recover_rejected_model(agent_run, runner_candidate, user_settings,
              model_id: e.model_id || resolved_model&.model_id)
              retry
            end
          rescue RunnerExecutionError => e
            last_error = "error"
            attempt_duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - attempt_started_at).round(1)
            if cancelled_by_cleanup?(agent_run)
              record_cleanup_cancelled_attempt(agent_run, attempt_label, runner, e, resolved_run_info: resolved_run_info)
              break
            end
            if deterministic_runner_config_error?(e.message)
              # Deterministic config errors (bad model id, unsupported CLI version) will
              # fail identically on every retry. Do not trip the transient circuit breaker —
              # opening it hides a misconfiguration behind a generic "unavailable" state and
              # accelerates runner exhaustion. Log at error level so the misconfiguration is
              # surfaced loudly; model-health drift (#2566) will alert from runners_attempted.
              logger.error(
                message: "agent_execution.deterministic_config_error",
                runner: runner,
                agent_run_id: agent_run.id,
                error: e.message,
                duration_seconds: attempt_duration
              )
            else
              record_runner_failure(user_settings, runner_state_name, runner_states)
              logger.warn(message: "agent_execution.runner_failed", runner: runner, agent_run_id: agent_run.id, error: e.message, duration_seconds: attempt_duration)
            end
            agent_run.record_runner_attempt(
              attempt_label,
              success: false,
              error_type: "error",
              error_message: e.message,
              duration_seconds: attempt_duration,
              diagnostics: e.diagnostics,
              **attempt_run_info(resolved_run_info, e)
            )

            # A dead/missing container would poison every remaining runner with
            # "No container provisioned". This happens when the failure killed the
            # container outright — e.g. an OOM kill during preflight, which Docker
            # surfaces as exit code 137 (SIGKILL) rather than a "not running" exec
            # error, so the message-based dead-container heuristic does not catch
            # it. Re-provision fresh infra before falling through; break when the
            # reprovision fails so the run fails cleanly instead of burning the
            # remaining runners against a container that no longer exists. Only
            # bother when a fallback actually remains — otherwise the loop is
            # about to end and the live container is left for normal cleanup.
            fallback_remaining = runners[(index + 1)..].to_a
            if fallback_remaining.any? && container_unavailable_for_fallback?(agent_run)
              break unless recover_container_for_fallback!(
                agent_run: agent_run,
                runner: runner,
                error_type: "error",
                error_message: e.message,
                fallback_remaining: fallback_remaining
              )
            end
          ensure
            record_verification_result_from_failed_attempt(agent_run) unless attempt_finished
          end

          index += 1
        end

        # When all runners were skipped due to cached rate-limit or
        # circuit-open state (no attempts made), compute the earliest
        # recovery time from runner states. Circuit-open recovery is
        # computed from circuit_opened_at plus the user's configured
        # circuit-breaker timeout.
        all_skipped_rate_limited = runners.any? && skipped_rate_limited_count == runners.size
        all_skipped_circuit_open = runners.any? && skipped_circuit_open_count == runners.size
        all_skipped_unavailable = runners.any? &&
          (skipped_rate_limited_count + skipped_circuit_open_count) == runners.size
        if rate_limit_reset_at.nil? && all_skipped_unavailable
          reset_candidates = runners.filter_map do |runner|
            state = runner_states[state_key_for(runner, runner_command_key(runner, agent_run, user_settings.user), user_settings.user)]
            next nil unless state

            [ state.rate_limited_until, circuit_recovery_at(state, user_settings) ].compact.min
          end
          rate_limit_reset_at = reset_candidates.min if reset_candidates.any?
          # Final fallback: if no runner state surfaced a reset time, assume
          # the circuit-breaker window so the run still has a recovery point
          # instead of being parked in rate_limited with no auto-retry.
          rate_limit_reset_at ||= Time.current + user_settings.circuit_breaker_timeout_seconds.seconds
        end

        # If a guardrail (e.g., cost budget enforcement from TokenUsageTracker)
        # paused the run during execution, preserve the paused state instead of
        # overwriting it with a terminal status.
        agent_run.reload
        return paused_result(agent_run_id) if agent_run.paused?

        error_type = "AllRunnersExhausted"
        error_message = "All runners exhausted"
        record_review_execution_diagnostic(agent_run, last_attempted_label, last_error)

        # When the only compatible runner(s) were all rate-limited or
        # circuit-open, surface the real cause instead of the generic
        # "all runners exhausted" message.
        if runners.size <= 1 && (all_skipped_unavailable || last_error == "rate_limited")
          selected_model = agent_run.model_selection&.llm_model
          if selected_model && runners.size == 1
            label = runner_attempt_label(runners.first, agent_run, user_settings.user)
            reason = if all_skipped_circuit_open && last_error != "rate_limited"
              "circuit open"
            else
              "rate limited"
            end
            error_message = "No compatible runner available: #{label} is the only runner compatible with #{selected_model.model_id} and it is currently #{reason}"
            error_type = "NoCompatibleRunnerAvailable"
          end
        end

        # All runners exhausted. Timeout takes precedence over rate_limited
        # because it indicates an actual execution attempt that should trigger
        # ProcessRunQueueJob to re-schedule work.
        if timeout_error.present?
          timed_out = !agent_run.finished? && agent_run.timeout!(error: timeout_error)
          Notifications::Rules::ZeroIterationTimeout.call(scope: agent_run) if timed_out
          # Skip queue processing when cleanup killed the run — the timeout
          # was not a real runner issue, so there is nothing to re-schedule.
          # (agent_run was reloaded above, so the model method sees current state)
          ProcessRunQueueJob.perform_later if timed_out && !agent_run.cancelled_by_cleanup?
        elsif !agent_run.finished? && last_error == "credential_busy"
          agent_run.rate_limit!(error: "Managed subscription credential is currently in use",
            reset_at: credential_retry_at)
        elsif !agent_run.finished? && (last_error == "rate_limited" || all_skipped_unavailable)
          runner_list = runners.any? ? runner_attempt_labels(runners, agent_run, user_settings.user).join(", ") : "none"
          unavailable_message = if error_type == "NoCompatibleRunnerAvailable"
            error_message
          elsif all_skipped_circuit_open && last_error != "rate_limited"
            "All runners circuit open: #{runner_list}"
          elsif all_skipped_unavailable && !all_skipped_rate_limited && last_error != "rate_limited"
            "All runners currently unavailable: #{runner_list}"
          else
            "All runners rate limited: #{runner_list}"
          end
          if rate_limit_kinds.any? && rate_limit_kinds.all? { |kind| kind == :subscription_usage }
            unavailable_message = "All runners blocked by a subscription usage limit: #{runner_list}"
          end
          agent_run.rate_limit!(
            error: unavailable_message,
            reset_at: rate_limit_reset_at
          )
        elsif !agent_run.finished?
          runner_list = runners.any? ? runner_attempt_labels(runners, agent_run, user_settings.user).join(", ") : "none"
          failure_error = if @issue_runner_retry_cap_exhausted
            cap = agent_run.project.effective_max_issue_runner_failures
            capped_list = @issue_runner_retry_capped_keys&.join(", ") || "unknown"
            "Issue abandoned: every available runner reached the per-issue retry cap (#{cap}). Capped providers: #{capped_list}"
          else
            "All runners exhausted: #{runner_list}"
          end
          agent_run.fail!(error: failure_error)
        end

        if @issue_runner_retry_cap_exhausted
          error_type = "IssueRunnerRetryCapExhausted"
          error_message = "All available runners reached the per-issue retry cap"
        end

        raise Temporalio::Error::ApplicationError.new(
          error_message,
          type: error_type,
          non_retryable: true
        )
      end
    end

    # Custom error classes for runner-specific failures
    class RunnerRateLimitError < StandardError
      attr_reader :reset_at, :limit_kind, :diagnostics
      attr_accessor :harness_identity

      def initialize(message, reset_at: nil, limit_kind: nil, diagnostics: {})
        super(message)
        @limit_kind = limit_kind
        @diagnostics = diagnostics.is_a?(Hash) ? diagnostics : {}
        @reset_at = reset_at || (SUBSCRIPTION_USAGE_LIMIT_BACKOFF.from_now if limit_kind == :subscription_usage)
      end
    end

    class RunnerAuthExpiredError < StandardError
      attr_reader :runner, :diagnostics
      attr_accessor :harness_identity

      def initialize(message, runner:, diagnostics: nil)
        super(message)
        @runner = runner
        @diagnostics = diagnostics
      end
    end

    class PreflightAuthExpiredError < RunnerAuthExpiredError; end
    class RunnerExecutionError < StandardError
      attr_reader :diagnostics
      attr_accessor :harness_identity

      def initialize(message = nil, diagnostics: {})
        @diagnostics = diagnostics
        super(message)
      end
    end
    class RunnerModelRejectedError < RunnerExecutionError
      attr_reader :model_id

      def initialize(message, model_id: nil)
        @model_id = model_id
        super(message)
      end
    end
    class PreflightTimeoutError < RunnerExecutionError; end
    class RunnerInfraExecutionError < RunnerExecutionError; end
    class PreStartInfrastructureError < RunnerInfraExecutionError; end
    ProviderExecutionError = RunnerExecutionError
    class RunnerTimeoutError < StandardError
      attr_reader :timeout_type, :diagnostics, :output_chars

      def initialize(message, timeout_type: nil, diagnostics: {}, output_chars: 0)
        @timeout_type = timeout_type
        @diagnostics = diagnostics
        @output_chars = output_chars
        super(message)
      end
    end
    ProviderTimeoutError = RunnerTimeoutError
    ProviderRateLimitError = RunnerRateLimitError
    class InfiniteLoopError < StandardError; end
    CommandContext = Struct.new(:runner_candidate, :runner, :user, keyword_init: true)
    CLAUDE_MISSING_AUTH = "Managed subscription authentication unavailable. Reconnect through Runner Logins."
    CLAUDE_SILENT_STARTUP_HEARTBEAT_KEYS = %w[
      output_received
      stdout_bytes
      stderr_bytes
      heartbeat_supported
      heartbeat_path_configured
      heartbeat_active
      heartbeat_age_seconds
    ].freeze

    private

    # @spec TEMPORAL-ORCHESTRATION-019
    def ensure_execution_admission!(agent_run)
      agent_run.with_lock do
        agent_run.reload
        raise_interrupted_exec if agent_run.external_metadata["interrupted_docker_exec"]
        return unless agent_run.finished?

        raise Temporalio::Error::ApplicationError.new(
          "Agent run is already terminal",
          type: "RunAgentAdmissionSuperseded",
          non_retryable: true
        )
      end
    end

    # @spec CONTAINER-RUNTIME-096
    def raise_interrupted_exec
      raise Temporalio::Error::ApplicationError.new(
        "Docker could not confirm the agent result. Inspect the original run before retrying.",
        type: "DockerExecInterrupted", non_retryable: true
      )
    end

    # Synchronizes marketplace-driven MCP server attachments for the current
    # runner attempt. Re-renders the run's marketplace entries for the chosen
    # runner key, then re-provisions MCP if the snapshot changed (or hasn't
    # been provisioned yet). Re-raises RunnerExecutionError unchanged so the
    # fallback loop can handle it; wraps other errors so they don't propagate
    # as the top-level activity error.
    def synchronize_marketplace_mcp_for_runner!(agent_run:, runner_candidate:, runner:, user:)
      return unless marketplace_attachments_attached?(agent_run)

      runner_key = marketplace_runner_key(runner_candidate, runner, user)
      previous_snapshot = Array(agent_run.mcp_server_snapshot).deep_dup

      AgentRun.transaction do
        MarketplaceEntries::RerenderForRun.call(agent_run: agent_run, provider_key: runner_key)

        next if previous_snapshot == Array(agent_run.mcp_server_snapshot) && agent_run.mcp_provisioned_servers.present?

        Containers::McpProvisioner.for(agent_run).provision(
          agent_run,
          network: Containers::Provision.network_for(agent_run: agent_run)
        )
      end
    rescue RunnerExecutionError
      raise
    rescue => e
      raise RunnerExecutionError, "Failed to synchronize marketplace MCP servers: #{e.message}"
    end

    def marketplace_attachments_attached?(agent_run)
      @marketplace_attachments_attached_cache ||= {}
      @marketplace_attachments_attached_cache[agent_run.id] ||=
        agent_run.agent_run_marketplace_entries.exists?
    end

    def marketplace_runner_key(runner_candidate, runner, user)
      runner_entry = runner_entry_for(runner_candidate, user)
      return runner_entry.runner_key if runner_entry

      RunnerSupport.runner_key_for_agent_type(runner)
    end

    def marketplace_runtime_env(runner_key)
      return {} unless @agent_run

      @marketplace_runtime_env ||= {}
      @marketplace_runtime_env[runner_key] ||= MarketplaceEntries::RuntimeAttachments.runtime_env(
        @agent_run,
        provider_key: runner_key
      )
    end

    def marketplace_runtime_preparation(runner_key)
      return unless @agent_run

      @marketplace_runtime_preparation ||= {}
      @marketplace_runtime_preparation[runner_key] ||= MarketplaceEntries::RuntimeAttachments.runtime_preparation(
        @agent_run,
        provider_key: runner_key
      )
    end

    def base_prompt_for(agent_run)
      prompt = agent_run.custom_prompt.presence || agent_run.send(:base_prompt)
      return prompt unless agent_run.maintenance_goal?

      [ prompt, agent_run.external_metadata.dig("maintenance_tool_evidence", "prompt_context") ].compact.join("\n\n")
    end

    def effective_prompt_for(agent_run:, base_prompt:, runner_key:)
      MarketplaceEntries::InjectIntoPrompt.call(
        agent_run: agent_run,
        prompt: base_prompt,
        provider_key: runner_key
      )
    end

    # @spec RUNNER-FALLBACK-013
    def selected_runner_runtime(runner_candidate, user, agent_run)
      runner_entry = runner_entry_for(runner_candidate, user) if runner_candidate
      required_zdr = agent_run&.external_metadata.to_h["zdr_required"]
      configured_runtime = runner_entry&.free_model_policy? ? nil : runner_entry&.agent_harness_runner_runtime(
        project: agent_run&.project, required_zdr: required_zdr
      )

      resolved_model = resolve_tier_model_for(runner_candidate, agent_run, user)
      if resolved_model&.failure? &&
          (agent_run&.explicit_model_request? ||
            (!runner_entry&.free_model_policy? && !direct_outbound_runner?(runner_candidate, user)))
        raise RunnerExecutionError, resolved_model.error
      end

      model_id = resolved_model&.model_id
      if runner_entry&.free_model_policy?
        # Fail loudly rather than fall through to an unpinned opencode
        # runtime. Without a resolvable free model, HarnessExecutionPlan
        # would plan a plain opencode run that silently leaves the
        # free-policy contract.
        if model_id.blank?
          raise RunnerExecutionError,
            "#{runner_entry.runner_key} runner #{runner_entry.id} has no resolvable free model for this run"
        end

        return runner_entry.free_model_policy_runner_runtime(
          project: agent_run&.project, model_id: model_id, required_zdr: required_zdr
        )
      end

      # @spec MODEL-SELECTION-007
      if model_id.blank?
        configured_id = runner_entry&.direct_outbound_model_id.presence || configured_runtime&.model
        if configured_id.present? && Models::RequestPolicy.reserved_id?(configured_id)
          raise RunnerExecutionError, "#{configured_id} requires an explicit per-run request"
        end
        if configured_id.present? && !Models::RequestPolicy.catalog_model(configured_id)
          raise RunnerExecutionError, "Unknown or ambiguous configured model '#{configured_id}'"
        end
        return configured_runtime
      end

      return AgentHarness::ProviderRuntime.new(model: model_id) unless configured_runtime

      # Re-qualify the resolved tier model with the runner's provider prefix.
      # resolve_tier_model_for returns the bare tier_model_ids value, which would
      # otherwise overwrite configured_runtime's already-qualified model and ship
      # an unqualified id (e.g. "MiniMax-M3") that opencode rejects with
      # ProviderModelNotFoundError.
      AgentHarness::ProviderRuntime.new(
        model: runner_entry.qualified_model_for(model_id),
        api_provider: configured_runtime.api_provider,
        base_url: configured_runtime.base_url,
        env: configured_runtime.env,
        flags: configured_runtime.flags,
        unset_env: configured_runtime.unset_env,
        chat_base_url: configured_runtime.chat_base_url,
        chat_model: configured_runtime.chat_model,
        chat_api_key: configured_runtime.chat_api_key,
        chat_max_tokens: configured_runtime.chat_max_tokens,
        chat_tools: configured_runtime.chat_tools,
        metadata: configured_runtime.metadata,
        privacy_routing: configured_runtime.privacy_routing
      )
    end

    # @spec MODEL-POLICY-024
    def snapshot_bound_runner_zdr_requirement!(agent_run)
      policy = agent_run.runner&.effective_privacy_policy(project: agent_run.project)
      return unless policy&.zdr_required
      return if agent_run.external_metadata.to_h["zdr_required"] == true

      agent_run.update!(external_metadata: agent_run.external_metadata.to_h.merge("zdr_required" => true))
    end

    def runtime_cache_key(runtime)
      return nil unless runtime

      [
        runtime.model,
        runtime.api_provider,
        runtime.base_url,
        runtime.env,
        runtime.unset_env,
        runtime.metadata,
        runtime.privacy_routing
      ]
    end

    # Direct-outbound runners (opencode, kilocode, pi, omp) bring their own
    # model from config and bypass the LlmModel tier catalog. A free-policy
    # runner is excluded because it still requires a tier-resolved free
    # model. Uses the runner entry when available; falls back to the
    # resolved runner key so bare agent-type candidates (e.g. "opencode")
    # are still recognized.
    def direct_outbound_runner?(runner_candidate, user)
      runner_entry = runner_entry_for(runner_candidate, user)
      tier_capability(user).direct_outbound_runner?(runner_entry || runner_candidate)
    end

    # Both predicates delegate to the shared stateless tier-capability query
    # so dispatch and the pre-dispatch gates (enqueue-time validation,
    # auto-pick filtering) evaluate the same contract (#4093).
    def runner_supports_tier?(runner_candidate, tier, user)
      # @spec RUNNER-FALLBACK-001
      tier_capability(user).supports_tier?(runner_candidate, tier)
    end

    def tier_capability(user)
      @tier_capabilities ||= {}.compare_by_identity
      @tier_capabilities[user] ||= Runners::TierCapability.new(user: user)
    end

    def resolved_model_info_for(resolved_model)
      result = {}
      result[:resolved_model_id] = resolved_model.model_id if resolved_model&.model_id.present?
      result[:resolved_provider_id] = resolved_model.provider_id if resolved_model&.provider_id.present?
      result[:resolution_source] = resolved_model.source if resolved_model&.source.present?
      result
    end

    # @spec RUNNER-FALLBACK-023
    def attempt_request_info(agent_run, runner_candidate, user)
      selection = agent_run.model_selection
      runner = runner_entry_for(runner_candidate, user)
      {
        requested_tier: requested_tier_for(agent_run),
        selected_model_id: selection&.llm_model&.model_id,
        selected_provider: selection&.llm_model&.provider,
        resolved_connection: runner&.auth_type
      }.compact
    end

    # @spec RUNNER-FALLBACK-023
    # Identity of the request a launched attempt sends to agent-harness: the
    # model and reasoning effort from the same ProviderRuntime that builds the
    # execution plan. Kept separate from the selected intent and the
    # harness-reported response so a configured runtime model that diverges
    # from the selection is attributed to the attempt that actually used it.
    # A runtime that cannot be resolved records nothing here; the launch path
    # raises the same error, so receipt recording never changes control flow.
    def attempt_request_identity(agent_run, runner_candidate, user)
      runtime = begin
        selected_runner_runtime(runner_candidate, user, agent_run)
      rescue RunnerExecutionError, AgentHarness::ConfigurationError
        nil
      end
      {
        request_model_id: runtime&.model,
        request_reasoning_effort: request_reasoning_effort_for(runtime)
      }.compact
    end

    def request_reasoning_effort_for(runtime)
      metadata = runtime&.metadata || {}
      (metadata[:reasoning_effort] || metadata["reasoning_effort"]).presence
    end

    def requested_tier_for(agent_run)
      return if agent_run.nil?

      agent_run.model_selection&.tier.presence || agent_run.model_selection&.llm_model&.tier
    end

    def resolve_tier_model_for(runner_candidate, agent_run, user)
      # @spec RUNNER-FALLBACK-002
      if agent_run&.explicit_model_request?
        return Runners::ResolveRequestedModel.call(
          runner: resolved_runner_for(runner_candidate, user),
          project: agent_run.project,
          agent_run: agent_run,
          model_id: agent_run.requested_model
        )
      end

      tier = requested_tier_for(agent_run)
      tier ||= configured_mid_tier_for(runner_candidate, user) if agent_run
      return nil if tier.blank?

      @resolved_tier_model_cache ||= {}
      cache_key = [ user&.id, agent_run&.id, resolution_runner_cache_key(runner_candidate), tier ]
      return @resolved_tier_model_cache[cache_key] if @resolved_tier_model_cache.key?(cache_key)

      resolution_runner = resolved_runner_for(runner_candidate, user)
      resolved = Runners::ResolveTierModel.call(
        runner: resolution_runner,
        tier: tier,
        user: user,
        project: agent_run&.project,
        goal: agent_run&.goal
      )
      if resolved.success? && Models::RequestPolicy.reserved?(LlmModel.find_by(model_id: resolved.model_id))
        resolved = Runners::ResolveTierModel::Result.new(
          error: "#{resolved.model_id} requires an explicit per-run request",
          error_type: :policy
        )
      end
      if resolved.error_type == :policy && agent_run && requested_tier_for(agent_run).blank?
        raise Temporalio::Error::ApplicationError.new(resolved.error,
          type: "ModelSelectionPolicyViolation", non_retryable: true)
      end
      validate_recovery_model!(resolved, agent_run) if agent_run && requested_tier_for(agent_run).blank?
      @resolved_tier_model_cache[cache_key] = resolved
    end

    # @spec RUNNER-FALLBACK-002
    def validate_recovery_model!(resolved, agent_run)
      return unless resolved.success?

      project = agent_run.project
      preferences = project.model_preferences
      model = LlmModel.find_by(model_id: resolved.model_id)
      excluded = Array(preferences["excluded_model_ids"]).include?(resolved.model_id)
      required = preferences["required_model_id"]
      provider_blocked = project.llm_provider_routing_restricted? &&
        (model.nil? || project.llm_provider_blocked?(model.provider))
      reason = if model && !model.active? && resolved.source != "verified_recovery"
        "configured model is inactive"
      elsif excluded || (required.present? && required != resolved.model_id) || provider_blocked
        "configured model violates project model policy"
      end
      return unless reason

      raise Temporalio::Error::ApplicationError.new(
        "Cannot recover missing model selection with #{resolved.model_id}: #{reason}",
        type: "ModelSelectionPolicyViolation", non_retryable: true
      )
    end

    def configured_mid_tier_for(runner_candidate, user)
      entry = resolved_runner_for(runner_candidate, user)
      return unless entry.persisted? && (entry.tier_model_ids&.dig("mid").present? || entry.tier_models&.dig("mid").present?)

      "mid"
    end

    # Resolves the persisted Runner record for a candidate, falling back from a
    # non-routing-key identifier (e.g. bare "codex") to a lookup by runner_key so
    # a user's configured tier_model_ids are used instead of an unconfigured
    # in-memory Runner.new placeholder. Falls back to that placeholder only when
    # no persisted Runner exists.
    def resolved_runner_for(runner_candidate, user)
      runner_key = RunnerSupport.runner_key_for_agent_type(runner_candidate)
      runner_entry_for(runner_candidate, user) ||
        (user && Runner.for_identifier(user, runner_key)) ||
        Runner.new(runner_key: runner_key)
    end

    def resolution_runner_cache_key(runner_candidate)
      return [ runner_candidate.class.name, runner_candidate.id || runner_candidate.runner_key ] if runner_candidate.is_a?(Runner)

      runner_candidate.to_s
    end

    def paused_result(agent_run_id)
      {
        agent_run_id: agent_run_id,
        success: false,
        paused: true,
        has_changes: false,
        output_present: false
      }
    end

    # Resolves user settings for the agent run by finding the appropriate user.
    # Tries the project creator first, then falls back to the account's owner member.
    def resolve_user_settings(agent_run)
      AgentRuns::UserSettingsResolver.call(project: agent_run.project, strict: true)
    rescue AgentRuns::UserSettingsResolver::MissingUserError
      raise Temporalio::Error::ApplicationError.new(
        "No user available for agent run settings",
        type: "MissingUser",
        non_retryable: true
      )
    end

    # Resolves max_execution_seconds with user setting taking precedence
    # over the project-level value. This allows users to override the
    # project default (eventually deprecating the project-level setting).
    def resolve_max_execution_seconds(agent_run, user_settings)
      configured = user_settings&.max_execution_seconds || agent_run.project.max_execution_seconds
      audit_budget = agent_run.external_metadata.dig("layered_verification", "budget", "max_minutes")
      return configured unless agent_run.layered_verification_audit_goal? && audit_budget.present?

      [ configured, audit_budget.to_i.minutes.to_i ].compact.min
    end

    def effective_startup_timeout(runner_key:, heartbeat:, effective_idle_timeout:, effective_timeout:, create_pr_goal:)
      startup_base = if create_pr_goal
        CREATE_PR_RUNNER_STARTUP_TIMEOUTS.fetch(canonical_runner(runner_key), DEFAULT_AGENT_STARTUP_TIMEOUT)
      else
        heartbeat.idle_timeout_for(effective_idle_timeout) ||
          effective_idle_timeout ||
          DEFAULT_AGENT_STARTUP_TIMEOUT
      end

      [ startup_base, effective_timeout ].compact.min
    end

    # Returns true when the run has had a prior runner attempt that produced
    # output (`output_chars > 0`). Used to apply progressive idle timeout:
    # runs with prior output are treated as proven-productive and receive extra
    # idle tolerance to accommodate tasks with irregular output patterns.
    # Runs that cold-started and produced nothing do not receive the bonus,
    # preserving fast failure for genuinely stalled runs.
    def prior_attempt_with_output?(agent_run)
      agent_run.runners_attempted.any? { |a| a["output_chars"].to_i > 0 }
    end

    # Builds the ordered list of runners to attempt.
    # Uses fallback runners if enabled, otherwise just the agent's type.
    # Rate-limit fallback runners are tracked separately (via
    # @rate_limit_fallbacks) and handled during execution; they do not
    # modify the runner order returned by this method.
    #
    # @return [Array<String>] Runner names in priority order
    def build_runner_order(agent_run, user_settings)
      if agent_run.selected_runner_only?
        runners = [ agent_run.runner&.routing_key ].compact
      elsif agent_run.runner
        runners = [ agent_run.runner.routing_key ]
        if user_settings.fallback_enabled
          runners.concat(user_settings.fallback_priority_for(primary_runner: agent_run.runner.routing_key, identifiers: true))
        end
      else
        runners =
          if user_settings.fallback_enabled
            fallback_runners = user_settings.fallback_priority_for(
              primary_runner: canonical_runner(agent_run.agent_type),
              identifiers: true
            )
            deduplicate_runner_candidates(
              primary_runner: agent_run.agent_type,
              fallback_runners: fallback_runners,
              user: user_settings.user
            )
          else
            [ agent_run.agent_type ].select { |runner| self.class.container_executable?(runner) }
          end
      end

      runners = runners.select do |runner_candidate|
        self.class.container_executable?(runner_command_key(runner_candidate, agent_run, user_settings.user))
      end
      if runners.empty? && fallback_to_default_runner?(agent_run)
        runners = default_runner_candidates(agent_run, user_settings)
      end

      # An explicit per-run model request is revalidated per candidate against
      # the exact pinned model in resolve_tier_model_for (RUNNER-FALLBACK-024),
      # so the generic catalog-tier filter must not drop a runner that can
      # execute the pinned model yet has no capability configured for that
      # model's tier.
      tier = agent_run.explicit_model_request? ? nil : requested_tier_for(agent_run)
      @tier_filter_emptied_order = false
      if tier.present?
        tier_capable, tier_incapable = runners.partition do |runner_candidate|
          runner_supports_tier?(runner_candidate, tier, user_settings.user)
        end
        tier_incapable.each do |runner_candidate|
          logger.warn(
            message: "agent_execution.runner_filtered_by_tier",
            agent_run_id: agent_run.id,
            runner: canonical_runner_candidate(runner_candidate, user_settings.user),
            tier: tier
          )
        end
        # Distinguishes "the tier filter dropped every candidate" (capability
        # drifted since the enqueue-time check passed) from an order that was
        # already empty before the filter, so #execute can surface the right
        # error type (#4093).
        # @spec RUNNER-FALLBACK-011
        @tier_filter_emptied_order = tier_capable.empty? && runners.any?
        runners = tier_capable
      end

      @rate_limit_fallbacks = agent_run.selected_runner_only? ? {} : load_rate_limit_fallbacks(user_settings.user)
      @inserted_rate_limit_fallbacks = Set.new

      # Reorder based on per-issue provider failure history so that runners
      # that have not yet failed for this issue are preferred over ones
      # that have. This implements the "try-all" policy: all available providers
      # get a chance before any single provider is retried.
      runners = apply_issue_aware_runner_ordering(runners, agent_run, user_settings.user)

      # Enforce the per-issue per-provider retry cap (#2513): providers that have
      # already failed the configured cap for this issue are excluded so the
      # remaining providers are tried instead. When every available provider is
      # capped the issue is abandoned and the (now empty) runner list fails the
      # run cleanly.
      runners = apply_issue_runner_retry_cap(runners, agent_run, user_settings.user)

      # @spec RUNNER-QUOTA-003, RUNNER-QUOTA-004
      # Incorporate upstream quota headroom: if the primary runner has < 20%
      # remaining and a fallback has ≥ 50%, prefer the fallback to avoid
      # routing into an almost-exhausted provider. Stale or unavailable quota
      # snapshots are ignored so routing falls back to the existing reactive
      # runner order.
      runners = apply_quota_aware_ordering(runners, agent_run, user_settings.user)

      # @spec RUNNER-SCHED-005, RUNNER-SCHED-006, RUNNER-SCHED-007
      runners = apply_time_window_restrictions(runners, agent_run, user_settings.user)

      runners
    end

    # Reorders runners so the candidate with the most quota headroom is
    # preferred when the primary runner is near exhaustion. Only fires when
    # stored quota data indicates the primary is below LOW_HEADROOM_THRESHOLD
    # and a fallback exceeds FALLBACK_PREFERRED_THRESHOLD. Returns the
    # original list unchanged when no quota data is available.
    def apply_quota_aware_ordering(runners, agent_run, user)
      return runners if runners.size <= 1
      return runners unless user

      quota_result = Runners::QuotaScore.call(runners: runners, user: user)
      primary = runners.first
      better = quota_result.better_fallback_for(primary, runners)
      return runners unless better

      reordered = [ better ] + runners.reject { |r| r == better }

      logger.info(
        message: "agent_execution.quota_aware_runner_reorder",
        agent_run_id: agent_run.id,
        primary_runner: canonical_runner_candidate(primary, user),
        preferred_runner: canonical_runner_candidate(better, user),
        primary_headroom: quota_result.headroom_for(primary),
        preferred_headroom: quota_result.headroom_for(better)
      )

      reordered
    end

    # @spec RUNNER-SCHED-005, RUNNER-SCHED-006, RUNNER-SCHED-007
    # Filters out block-mode runners and moves deprioritize-mode runners to
    # the end of the ordered list, based on each runner's time_restrictions
    # config evaluated against the current time.
    def apply_time_window_restrictions(runners, agent_run, user)
      return runners if runners.empty?

      now = Time.current
      deprioritized = []
      normal = []

      runners.each do |runner_candidate|
        runner = runner_entry_for(runner_candidate, user)
        if runner.nil? || runner[:time_restrictions].blank?
          normal << runner_candidate
        else
          # Build one TimeWindowCheck per runner instead of calling
          # blocked_by_time_window? + deprioritized_by_time_window?
          # separately (each allocates its own check + JSONB parse).
          check = runner.time_window_check(now: now)
          if check.blocked_at?
            logger.info(
              message: "agent_execution.runner_filtered_by_time_window",
              agent_run_id: agent_run.id,
              runner: canonical_runner_candidate(runner_candidate, user),
              mode: "block"
            )
          elsif check.deprioritized_at?
            deprioritized << runner_candidate
          else
            normal << runner_candidate
          end
        end
      end

      if deprioritized.any?
        logger.info(
          message: "agent_execution.runner_deprioritized_by_time_window",
          agent_run_id: agent_run.id,
          runners: deprioritized.map { |r| canonical_runner_candidate(r, user) }
        )
      end

      normal + deprioritized
    end

    # Reorders runners based on per-issue failure history.
    #
    # Runners that have not yet failed for this issue are sorted before
    # runners that have, using a stable sort to preserve the user's
    # configured priority order within each tier.
    #
    # Only applies when the agent run is associated with an issue.
    # Returns the original list unchanged when no issue-level failure
    # history exists or the run is not issue-scoped.
    def apply_issue_aware_runner_ordering(runners, agent_run, user)
      return runners unless agent_run.issue_id.present?
      return runners if runners.size <= 1

      failure_counts = AgentRuns::IssueRunnerFailureHistory.call(agent_run: agent_run)
      return runners if failure_counts.empty?

      annotated = runners.each_with_index.map do |runner_candidate, idx|
        key = canonical_runner_candidate(runner_candidate, user)
        [ runner_candidate, failure_counts.fetch(key, 0), idx ]
      end

      reordered = annotated.sort_by { |_, count, idx| [ count, idx ] }.map(&:first)

      if reordered != runners
        logger.info(
          message: "agent_execution.issue_aware_runner_reorder",
          agent_run_id: agent_run.id,
          issue_id: agent_run.issue_id,
          original_order: runners.map { |r| canonical_runner_candidate(r, user) },
          reordered_order: reordered.map { |r| canonical_runner_candidate(r, user) },
          failure_counts: failure_counts
        )
      end

      reordered
    end

    # Enforces the per-issue per-provider retry cap (#2513) for auto-pick,
    # issue-scoped runs. Providers whose canonical key has reached the
    # configured cap for this issue are removed from the candidate list so the
    # remaining providers are attempted first. When filtering removes every
    # candidate (every available provider is capped) the issue is marked
    # abandoned — the empty list then fails the run cleanly downstream.
    #
    # Manual runs (auto_pick == false) intentionally bypass the cap: an explicit
    # user-triggered run is an override and may target a capped provider on
    # purpose. Abandonment is also cleared on success elsewhere, so a manual
    # override that succeeds clears the abandonment flag for subsequent auto-pick.
    # Clearing the flag also resets the failure-count window (see
    # Issue#clear_runner_retry_abandonment!), so prior failures that tripped the
    # cap no longer count toward it after the clear — otherwise the very next
    # dispatch would find every provider still over the (unreset) cap and
    # immediately re-abandon the issue, defeating the clear (#4092).
    def apply_issue_runner_retry_cap(runners, agent_run, user)
      return runners unless retry_cap_applicable?(agent_run)
      return runners if runners.empty?

      cap = agent_run.project.effective_max_issue_runner_failures
      return runners unless cap.present? && cap.positive?

      capped = AgentRuns::IssueRunnerRetryCap.capped_runner_keys(
        project: agent_run.project,
        issue: agent_run.issue,
        goal: agent_run.goal,
        cap: cap,
        exclude_run_id: agent_run.id
      )
      return runners if capped.empty?

      filtered = runners.reject do |runner_candidate|
        capped.include?(canonical_runner_candidate(runner_candidate, user))
      end

      if filtered.empty?
        @issue_runner_retry_cap_exhausted = true
        @issue_runner_retry_capped_keys = capped.to_a.sort
        abandon_issue_due_to_retry_cap(agent_run, capped, cap)
      elsif filtered != runners
        logger.info(
          message: "agent_execution.issue_runner_retry_cap_filtered",
          agent_run_id: agent_run.id,
          issue_id: agent_run.issue_id,
          retry_cap: cap,
          capped_runners: capped.to_a.sort,
          remaining_runners: filtered.map { |r| canonical_runner_candidate(r, user) }
        )
      end

      filtered
    end

    # The retry cap only governs automated scheduling of issue-scoped work goals
    # (create_pr / analyze_issue). Manual runs and non-issue goals are unaffected.
    def retry_cap_applicable?(agent_run)
      agent_run.auto_pick? &&
        agent_run.issue_id.present? &&
        agent_run.goal.in?(%w[create_pr analyze_issue])
    end

    # A no-tier failure happens before any runner attempt, so it is deliberately
    # absent from IssueRunnerFailureHistory. Bound this distinct configuration
    # failure using the same goal-scoped limit that protects execution retries.
    # @spec RUNNER-FALLBACK-012
    def abandon_issue_due_to_tier_dispatch_failures(agent_run, tier)
      return unless retry_cap_applicable?(agent_run)

      cap = agent_run.project.effective_max_issue_runner_failures
      return unless cap.present? && cap.positive?

      prior_failures = AgentRuns::IssueDispatchFailureHistory.for_issue(
        project: agent_run.project,
        issue: agent_run.issue,
        goal: agent_run.goal,
        exclude_run_id: agent_run.id
      )
      return unless prior_failures + 1 >= cap

      reason = "No runner supports tier #{tier} — fix runner tier configuration or project model preferences."
      agent_run.issue.abandon_due_to_runner_retry_cap!(reason: reason, cap: cap, runner_keys: [])
    rescue => e
      logger.error(
        message: "agent_execution.tier_dispatch_abandon_failed",
        agent_run_id: agent_run.id,
        issue_id: agent_run.issue_id,
        error: e.message
      )
    end

    def abandon_issue_due_to_retry_cap(agent_run, capped_keys, cap)
      issue = agent_run.issue
      return unless issue

      reason = "All available runners reached the per-issue retry cap (#{cap}) after " \
               "repeated failures and were excluded: #{capped_keys.to_a.sort.join(', ')}."
      issue.abandon_due_to_runner_retry_cap!(reason: reason, cap: cap, runner_keys: capped_keys.to_a)
    rescue => e
      logger.error(
        message: "agent_execution.runner_retry_abandon_failed",
        agent_run_id: agent_run.id,
        issue_id: issue&.id,
        error: e.message
      )
    end

    # @spec EAGER-QUEUE-010
    def clear_issue_runner_retry_abandonment(agent_run)
      # PR runs must pass the write guard and complete PR publication first.
      return if agent_run.create_pr_goal?

      issue = agent_run.issue
      return unless issue&.runner_retry_abandoned?

      # Anchor the reset window to this run's creation time, not to "now": the
      # run may have already recorded a failed fallback attempt (e.g. claude
      # failing before codex succeeded) earlier in its own runners_attempted.
      # Stamping "now" would post-date that attempt and incorrectly drop it
      # from future failure-count history (see Issue#clear_runner_retry_abandonment!).
      issue.clear_runner_retry_abandonment!(window_reset_at: agent_run.created_at)
    rescue => e
      logger.error(
        message: "agent_execution.runner_retry_abandonment_clear_failed",
        agent_run_id: agent_run.id,
        issue_id: issue&.id,
        error: e.message
      )
    end

    # Checks if a runner is currently unavailable (rate limited or circuit open).
    #
    # @return [Boolean] true if runner should be skipped
    def runner_unavailable?(user_settings, runner_state_name, runner_states)
      state = runner_states.fetch(runner_state_name) do
        runner_states[runner_state_name] = user_settings.user.runner_states.find_by(runner_name: runner_state_name)
      end
      return false unless state

      # Check for circuit recovery before deciding
      state.check_circuit_recovery!(timeout: user_settings.circuit_breaker_timeout_seconds)

      state.unavailable?
    end

    # Records a rate limit for a runner.
    def persist_rate_limit(user_settings, runner_state_name, runner_states, reset_at = nil, limit_kind: nil)
      state = runner_state_for(user_settings, runner_state_name, runner_states)
      state.mark_rate_limited!(reset_at: reset_at, limit_kind: limit_kind)
    end

    def rate_limit_diagnostics(error)
      safe = error.diagnostics.is_a?(Hash) ? error.diagnostics.stringify_keys : {}
      return safe unless error.limit_kind

      safe.merge("limit_kind" => error.limit_kind.to_s)
    end

    # Records a successful runner execution.
    def record_runner_success(user_settings, runner_state_name, runner_states = nil)
      state = runner_states ? runner_states[runner_state_name] : user_settings.user.runner_states.find_by(runner_name: runner_state_name)
      state&.record_success!
    end

    # Records a failed runner execution.
    def record_runner_failure(user_settings, runner_state_name, runner_states,
      threshold: user_settings.circuit_breaker_failure_threshold,
      half_open_failure_threshold: RunnerState::DEFAULT_HALF_OPEN_FAILURE_THRESHOLD)
      state = runner_state_for(user_settings, runner_state_name, runner_states)
      state.record_failure!(
        threshold: threshold,
        decay_window: user_settings.circuit_breaker_timeout_seconds,
        half_open_failure_threshold: half_open_failure_threshold
      )
    end

    def preflight_timeout_failure_threshold(user_settings)
      [ user_settings.circuit_breaker_failure_threshold, PREFLIGHT_TIMEOUT_CIRCUIT_BREAKER_THRESHOLD ].min
    end

    # Estimated time at which an open runner circuit will transition to
    # half-open. Used when every runner was skipped due to circuit-open
    # state so the agent run can be re-queued instead of failing. When
    # circuit_opened_at is missing (e.g. state created without the standard
    # transition), assume the circuit just opened so callers still get a
    # non-nil reset time instead of stalling the run indefinitely.
    def circuit_recovery_at(state, user_settings)
      return nil unless state&.circuit_open?
      opened_at = state.circuit_opened_at || Time.current
      opened_at + user_settings.circuit_breaker_timeout_seconds.seconds
    end

    # True when the agent run we're executing has already been force-timed-out
    # by external cleanup (e.g. `dev:cleanup` or `StaleRunDetectorJob` killed
    # our container). In that case the failure we just rescued was caused by
    # cleanup, not by the runner, so we must not penalize the circuit breaker.
    def cancelled_by_cleanup?(agent_run)
      agent_run.reload
      agent_run.cancelled_by_cleanup?
    rescue ActiveRecord::RecordNotFound
      false
    end

    # Mirror of the failed-attempt bookkeeping for externally-cancelled runs:
    # records the attempt with a distinct error_type so the UI can show what
    # happened, but skips both record_runner_failure and the standard warn
    # log (which would imply a real runner problem).
    def record_cleanup_cancelled_attempt(agent_run, attempt_label, runner, error, resolved_run_info: {})
      agent_run.record_runner_attempt(attempt_label, success: false, error_type: "cancelled_by_cleanup", **resolved_run_info)
      logger.info(
        message: "agent_execution.cancelled_by_cleanup",
        runner: runner,
        agent_run_id: agent_run.id,
        error: error.message
      )
    end

    # @spec REVIEW-RESULT-001
    def record_review_execution_diagnostic(agent_run, route, last_error)
      return if route.blank?

      category = if agent_run.cancelled_by_cleanup?
        "cancelled_by_cleanup"
      elsif last_error == "timeout"
        "timed_out"
      elsif last_error == "auth_expired"
        "auth_expired"
      elsif last_error == "rate_limited"
        "rate_limited"
      else
        "failed"
      end
      agent_run.record_review_execution_diagnostic!(selected_execution_route: route, agent_result_category: category)
    end

    # @spec RUNNER-FALLBACK-026
    def claude_renewal_failed?(agent_run, runner, runner_entry)
      return false unless canonical_runner(runner) == "claude" && !runner_entry&.api_key?

      RunnerAuthMaterialization.exists?(agent_run: agent_run, runner_key: "claude",
        container_id: agent_run.container_id, auth_source: "none")
    end

    # Returns the canonical settings-level runner name for a given agent type.
    def canonical_runner(runner)
      AGENT_TYPE_TO_RUNNER.fetch(runner, runner)
    end

    def default_runner_candidates(agent_run, user_settings)
      first_key = RunnerSupport.container_executable_runner_keys.first
      default_fallback = first_key ? RunnerSupport.agent_type_for(first_key) : "claude_code"

      candidates = [
        user_settings.default_runner_identifier_for_goal(agent_run.goal),
        default_fallback
      ].compact_blank

      seen = Set.new
      candidates.each_with_object([]) do |runner_candidate, runnable|
        runner = runner_command_key(runner_candidate, agent_run, user_settings.user)
        next unless self.class.container_executable?(runner)

        canonical = canonical_runner(runner)
        next if seen.include?(canonical)

        seen << canonical
        runnable << runner_candidate
      end
    end

    def fallback_to_default_runner?(agent_run)
      return false if agent_run.selected_runner_only?

      return true if agent_run.runner.present?

      runner_key = Runner.runner_key_for_agent_type(agent_run.agent_type)
      AgentRun::AGENT_TYPES.include?(agent_run.agent_type) &&
        RunnerSupport.supported_runner_key?(runner_key)
    end

    def runner_state_for(user_settings, runner_state_name, runner_states)
      runner_states[runner_state_name] ||= user_settings.runner_state_for(runner_state_name)
    end

    def load_runner_state_cache(user, runners)
      runner_state_names = runners.map { |runner| state_key_for(runner, runner_command_key(runner, nil, user), user) }.uniq
      user.runner_states.where(runner_name: runner_state_names).index_by(&:runner_name)
    end

    # @spec RUNNER-FALLBACK-025, REVIEW-RESULT-001, REVIEW-RESULT-005
    def fail_pre_start!(agent_run, route)
      message = agent_run.runners_attempted.last.fetch("error_message")
      agent_run.with_lock do
        if agent_run.fail!(error: message)
          agent_run.record_review_execution_diagnostic!(selected_execution_route: route,
            agent_result_category: Reviews::EnvironmentBlockedRuns::PRE_START_CATEGORY,
            release_condition: PRE_START_RELEASE_CONDITION)
        end
      end
      raise Temporalio::Error::ApplicationError.new(message, type: "PreStartInfrastructureFailed", non_retryable: true)
    end

    # @spec RUNNER-FALLBACK-025
    def pre_start_environment(agent_run)
      environment = reconnect_container(agent_run)
      return environment if environment.container_running?

      diagnostics = environment.oom_exit_diagnostics
      reasons = []
      reasons << "OOM killed" if diagnostics[:oom_killed]
      reasons << "exit code #{diagnostics[:container_exit_code]}" if diagnostics[:container_exit_code]
      reasons << "finished at #{diagnostics[:container_finished_at]}" if diagnostics[:container_finished_at].present?
      raise PreStartInfrastructureError.new(
        "Container #{agent_run.container_id} is not running. Container state: #{reasons.join(', ').presence || 'unknown'}",
        diagnostics: diagnostics
      )
    rescue Temporalio::Error::ApplicationError => e
      raise unless e.type == "ContainerNotProvisioned"

      raise PreStartInfrastructureError, e.message
    rescue Containers::Provision::ProvisionError => e
      raise unless e.cause.is_a?(Docker::Error::NotFoundError)

      raise PreStartInfrastructureError, e.message
    end

    # Runs the agent with a specific runner.
    # Raises RunnerRateLimitError, RunnerTimeoutError, or RunnerExecutionError on failure.
    #
    # @return [Hash] The pre-agent SHA, active execution environment, and whether output was present
    def run_agent_with_runner(agent_run, runner_candidate, prompt, user_settings)
      execution_environment = pre_start_environment(agent_run)
      runner = runner_command_key(runner_candidate, agent_run, user_settings.user)

      unless self.class.container_executable?(runner)
        raise RunnerExecutionError, "Unsupported runner: #{runner}"
      end

      # Assemble effective MCP servers from the run's provisioned state so
      # harness_execution_plan_for can pass them to agent-harness for
      # runner-specific translation. Stored as an instance variable so the
      # plan builder (which does not receive agent_run) can read it.
      @effective_mcp_servers = effective_mcp_servers_for(agent_run)
      validate_runner_mcp_support!(runner, @effective_mcp_servers)

      # Refresh the co-author trailer file before the agent runs so any
      # intermediate commits it creates via the commit-msg hook carry the
      # trailer for the runner actually producing them. Without this,
      # rate-limit fallback would leave the hook bound to the initial
      # runner's trailer for every subsequent commit in the run.
      if agent_run.repo_cloned?
        refresh_co_author_trailer(execution_environment, agent_run, runner_candidate, user_settings.user)
      end

      prompt, verification_fallback_result = augment_prompt_for_goal(agent_run, prompt)
      command_context = CommandContext.new(
        runner_candidate: runner_candidate,
        runner: runner,
        user: user_settings.user
      )
      command = build_command(command_context, prompt, agent_run: agent_run)
      command_env = command_env_for(command_context, prompt)
      command_preparation = command_preparation_for(command_context, prompt, agent_run: agent_run)
      provider_runtime = selected_runner_runtime(runner_candidate, user_settings.user, agent_run)

      resolved_harness_provider = begin
        harness_provider_for(runner)
      rescue AgentHarness::ConfigurationError, KeyError
        nil
      end

      heartbeat = Containers::HeartbeatSetup.new(
        runner: runner,
        worktree_path: agent_run.worktree_path,
        host_heartbeat_path: execution_environment.heartbeat_host_path,
        harness_provider: resolved_harness_provider
      )
      if heartbeat.available?
        command_env = command_env.merge(heartbeat.env)
        command_preparation = merge_preparations(command_preparation, heartbeat.preparation)
      end

      raise RunnerExecutionError, "Agent run already finished with status #{agent_run.status}" if agent_run.finished?

      # @spec TEMPORAL-ORCHESTRATION-005 — queue-admitted runs are already
      # marked running for visibility, but started_at stays reserved for actual
      # execution start so timeout/staleness semantics still begin here.
      agent_run.start! if !agent_run.running? || agent_run.started_at.blank?

      Containers::TokenOptimization.rtk_init_for_runner(container_service: execution_environment, runner_key: runner)

      pre_agent_sha = capture_head_sha(execution_environment, agent_run)

      # @spec RUNNER-FALLBACK-019
      with_periodic_heartbeat(
        "preflight",
        runner,
        agent_run: agent_run,
        on_cancellation: -> { execution_environment.stop_container(force: true) }
      ) do
        run_runner_preflight!(
          agent_run: agent_run,
          execution_environment: execution_environment,
          command_context: command_context,
          runner: runner,
          execution_env: command_env,
          provider_runtime: provider_runtime
        )
      end

      agent_run.log!("system", "Starting #{runner} agent in container")
      agent_run.log!("system", "Prompt: #{prompt.truncate(500)}")
      log_container_context(agent_run, runner)
      execution_started_at = Time.current
      response = nil

      effective_timeout = if agent_run.create_issue_goal? || agent_run.enhance_issue_goal? || agent_run.analyze_issue_goal?
        user_settings&.issue_goal_timeout_seconds || DEFAULT_ISSUE_GOAL_TIMEOUT
      else
        user_settings&.agent_timeout_seconds || agent_timeout
      end

      # Cap timeout by the resolved max execution time limit (user setting
      # overrides project default). Uses started_at to compute remaining
      # budget so the limit covers the full run, not just a single runner attempt.
      max_exec = resolve_max_execution_seconds(agent_run, user_settings)
      if max_exec && agent_run.started_at
        remaining = (max_exec - (Time.current - agent_run.started_at).to_i).clamp(1, max_exec)
        effective_timeout = [ effective_timeout, remaining ].min
      end

      effective_idle_timeout = if agent_run.create_issue_goal? || agent_run.enhance_issue_goal? || agent_run.analyze_issue_goal?
        user_settings&.issue_goal_idle_timeout_seconds || DEFAULT_ISSUE_GOAL_IDLE_TIMEOUT
      elsif agent_run.review_goal?
        user_settings&.review_goal_idle_timeout_seconds || DEFAULT_REVIEW_GOAL_IDLE_TIMEOUT
      elsif agent_run.create_pr_goal?
        per_runner_idle = CREATE_PR_RUNNER_IDLE_TIMEOUTS.fetch(runner, DEFAULT_CREATE_PR_IDLE_TIMEOUT)
        user_idle = user_settings&.create_pr_idle_timeout_seconds
        # nil means the user has not customized the setting; use per-runner
        # tuned defaults with optional progressive escalation.
        # Any non-nil value is an explicit user choice and is honored verbatim
        # (no multiplier applied), including a deliberate 360 s selection.
        if user_idle.nil?
          base_idle = per_runner_idle
          prior_attempt_with_output?(agent_run) ? (base_idle * RETRY_IDLE_TIMEOUT_MULTIPLIER).ceil : base_idle
        else
          user_idle
        end
      end
      startup_timeout = effective_startup_timeout(
        runner_key: runner,
        heartbeat: heartbeat,
        effective_idle_timeout: effective_idle_timeout,
        effective_timeout: effective_timeout,
        create_pr_goal: agent_run.create_pr_goal?
      )

      # Periodic heartbeats during container execution complement the
      # checkpoint heartbeats at runner attempt boundaries (lines 106, 129).
      # Runner calls can run for many minutes, so without periodic
      # heartbeats the 120s heartbeat_timeout would fire mid-execution.
      result = with_periodic_heartbeat(
        "executing",
        runner,
        agent_run: agent_run,
        on_cancellation: -> { execution_environment.stop_container(force: true) },
        on_heartbeat_failure: -> { execution_environment.cancel_current_execution }
      ) do
        execution_environment.execute(
          command,
          timeout: effective_timeout,
          startup_timeout: startup_timeout,
          idle_timeout: heartbeat.idle_timeout_for(effective_idle_timeout),
          env: command_env,
          preparation: command_preparation,
          **command_stdin_options(command_context, prompt, agent_run: agent_run),
          heartbeat_path: heartbeat.available? ? heartbeat.heartbeat_path : nil,
          abort_patterns: abort_patterns_for(runner),
          cancellable: true
        )
      end
      stdout = normalize_output_text(result[:stdout])
      stderr = normalize_output_text(result[:stderr])
      classification_output = [ stderr, redact_tool_output_for_classification(runner, stdout) ].compact.join("\n").strip
      sanitized_output = strip_prompt_echo(classification_output, prompt)

      response = track_harness_tokens(
        agent_run,
        runner_candidate,
        runner,
        user_settings.user,
        result,
        execution_started_at,
        requested_model: provider_runtime&.model
      )

      raise_classified_provider_state!(
        agent_run: agent_run,
        runner: runner,
        runner_candidate: runner_candidate,
        user: user_settings.user,
        stdout: stdout,
        stderr: stderr,
        sanitized_output: sanitized_output
      )

      if result.success?
        # Detect runner credit/quota errors that slip through as successful
        # exits. Some runners (e.g. OpenRouter) return a billing error as
        # the only stdout line with exit code 0. The agent never actually ran,
        # so treat this as a runner failure to trigger fallback/retry.
        #
        # Rate-limit classification takes precedence over generic quota
        # failures because some providers use quota-shaped wording for
        # retryable usage caps (for example, GLM free-model limits).
        if successful_exit_rate_limit_error?(sanitized_output, runner_key: runner)
          reset_at = rate_limit_reset_at(runner, sanitized_output)
          raise ProviderRateLimitError.new("Rate limited by #{runner}", reset_at: reset_at)
        end

        if runner_model_not_found_error?(sanitized_output)
          raise RunnerExecutionError,
            "Runner model not found error from #{runner}: #{sanitized_output.truncate(500)}"
        end

        raise_auth_expired_if_detected!(runner: runner, stdout: stdout, stderr: stderr, fallback_output: sanitized_output)

        output_present = stdout.present? || stderr.present?
        output_chars = stdout.to_s.length + stderr.to_s.length
        run_lid_coherence_check(agent_run: agent_run, execution_environment: execution_environment)
        agent_run.log!("system", "Agent execution succeeded with #{runner}")
        return {
          pre_agent_sha: pre_agent_sha,
          output_present: output_present,
          output_chars: output_chars,
          harness_identity: harness_identity_for(response),
          execution_environment: execution_environment,
          verification_fallback_result: verification_fallback_result,
          review_threads_already_addressed: review_threads_already_addressed?(stdout: stdout, stderr: stderr, prompt: prompt)
        }
      end

      output = (stderr.presence || stdout).to_s.strip

      raise_auth_expired_if_detected!(runner: runner, stdout: stdout, stderr: stderr, fallback_output: sanitized_output)

      # Check if this is a rate limit error
      if rate_limit_error?(sanitized_output, runner_key: runner)
        reset_at = rate_limit_reset_at(runner, sanitized_output)
        raise RunnerRateLimitError.new("Rate limited by #{runner}", reset_at: reset_at)
      end

      # Other execution error
      raise RunnerExecutionError.new(
        "Agent exited with code #{result[:exit_code]}#{exit_annotation(result)}: #{output.truncate(500)}",
        diagnostics: result[:diagnostics] || {})
    rescue Containers::DockerExecWithStdin::InterruptedExec => e
      agent_run.with_lock do
        agent_run.update!(external_metadata: agent_run.external_metadata.merge("interrupted_docker_exec" => e.diagnostics.stringify_keys))
      end
      Containers::RetainFailedWorkspace.call(agent_run:, container_id: agent_run.container_id, reason: "docker_exec_interrupted")
      AgentRuns::DockerInterruption.publish(agent_run)
      raise_interrupted_exec
    rescue Containers::Provision::TimeoutError => e
      # execution_started_at is nil if the timeout fires before execution
      # begins (e.g. during start!/callbacks); recent_timeout_output
      # short-circuits on blank.
      timeout_output, output_chars = recent_timeout_output(agent_run, since: execution_started_at, prompt: prompt, runner_key: runner)
      if timeout_rate_limit_error?(timeout_output, runner_key: runner)
        reset_at = rate_limit_reset_at(runner, timeout_output)
        raise RunnerRateLimitError.new("Rate limited by #{runner}", reset_at: reset_at)
      end

      timeout_type = case e
      when Containers::Provision::StartupTimeoutError then "startup"
      when Containers::Provision::IdleTimeoutError then "idle"
      else "wall_clock"
      end
      diagnostics = timeout_attempt_diagnostics(
        timeout_error: e,
        timeout_type: timeout_type,
        heartbeat: heartbeat,
        effective_timeout: effective_timeout,
        startup_timeout: startup_timeout,
        effective_idle_timeout: effective_idle_timeout
      )
      if claude_silent_startup_heartbeat_failure?(
        runner: runner,
        timeout_type: timeout_type,
        diagnostics: e.diagnostics
      )
        raise RunnerInfraExecutionError.new(
          claude_silent_startup_heartbeat_failure_message(
            timeout_type: timeout_type,
            diagnostics: e.diagnostics
          ),
          diagnostics: diagnostics.merge("startup_diagnosis" => "heartbeat_setup_unreadable")
        )
      end
      raise RunnerTimeoutError.new(
        "#{timeout_type}_timeout: #{e.message}",
        timeout_type: timeout_type,
        output_chars: output_chars,
        diagnostics: diagnostics
      )
    rescue Containers::Provision::OutputAbortError => e
      detail = e.detail.to_s
      raise_classified_provider_state!(
        agent_run: agent_run,
        runner: runner,
        runner_candidate: runner_candidate,
        user: user_settings.user,
        stdout: "",
        stderr: detail.presence || e.matched_output.to_s,
        sanitized_output: detail.presence || e.matched_output.to_s
      )
      if output_abort_rate_limit_error?(e, runner_key: runner)
        # Classify as rate-limited so dashboards and retry logic apply backoff.
        reset_at = rate_limit_reset_at(runner, detail.presence || e.matched_output.to_s)
        raise RunnerRateLimitError.new(
          "Rate limited by #{runner}: #{detail.truncate(200).presence || e.matched_output.to_s.truncate(200)}",
          reset_at: reset_at
        )
      end

      # A streaming error/turn.failed JSONL event with a non-rate-limit payload
      # is a generic execution failure. Surface the real error text in the
      # message so deterministic_runner_config_error? (model/CLI-version
      # patterns) can match and skip the circuit breaker for config faults.
      raise RunnerExecutionError,
        "Runner aborted on streaming event: #{detail.presence || e.matched_output.to_s}"
    rescue Containers::Provision::ExecutionError => e
      # A container that died mid-execution is infrastructure failure, not a
      # runner fault. Classify it as infra so it does not trip the per-runner
      # circuit breaker (which otherwise cascades into every later run skipping
      # this runner as "unavailable") and so the loop re-provisions a fresh
      # container for the next runner.
      if container_not_running_error?(e.message)
        raise RunnerInfraExecutionError.new(
          "Container died during execution: #{e.message}",
          diagnostics: e.diagnostics
        )
      end

      raise RunnerExecutionError.new("Docker exec error: #{e.message}", diagnostics: e.diagnostics)
    rescue RunnerRateLimitError, RunnerAuthExpiredError, RunnerExecutionError => e
      e.harness_identity = harness_identity_for(response) if response
      raise
    end

    # @spec RUNNER-FALLBACK-014, CONTAINER-RUNTIME-050
    def run_runner_preflight!(agent_run:, execution_environment:, command_context:, runner:, execution_env:, provider_runtime:)
      # Run the runner-owned harness preflight (auth, CLI version,
      # OPENAI_BASE_URL reachability) when available — fails fast before
      # the smoke exec below.  The smoke exec always runs as a safety
      # net regardless of whether the harness supports preflight_check.
      #
      # Skip the harness preflight for subscription-auth runners: it
      # runs outside the container where OAuth credentials (auth.json,
      # .credentials.json) are unavailable.  The harness auth check only
      # understands API keys, so subscription auth always appears invalid.
      # The smoke-exec preflight below runs inside the container with the
      # correct environment and will catch real auth failures.
      runner_entry = runner_entry_for(command_context.runner_candidate, command_context.user)
      subscription_auth = runner_entry&.subscription? &&
        RunnerSupport.subscription_auth_unset_vars_for(runner_entry.runner_key).any?
      harness_provider = preflight_provider_instance(command_context)
      harness_preflight_passed = false
      if harness_provider && !subscription_auth
        harness_preflight = run_harness_preflight!(
          agent_run: agent_run,
          harness_provider: harness_provider,
          runner: runner,
          execution_env: execution_env,
          provider_runtime: provider_runtime
        )
        harness_preflight_passed = harness_preflight == :performed
      end

      prompt = runner_preflight_prompt_for(runner)
      preflight_timeout = preflight_timeout_seconds_for(command_context.runner_candidate, command_context.user)
      smoke_environment_id = agent_run.container_id

      smoke_attempt = 0
      result = begin
        smoke_attempt += 1
        execute_smoke_with_state_repair(
          agent_run: agent_run,
          execution_environment: execution_environment,
          command_context: command_context,
          runner: runner,
          preflight_timeout: preflight_timeout,
          prompt: prompt
        )
      rescue Containers::Provision::TimeoutError => e
        environment_available = smoke_attempt < 2 && e.diagnostics[:container_stop_requested] != true && smoke_retry_environment_available?(
          agent_run,
          execution_environment,
          container_id: smoke_environment_id
        )
        if environment_available
          logger.info(
            message: "agent_execution.preflight_smoke_timeout_retry",
            agent_run_id: agent_run.id,
            runner: runner.to_s,
            attempt: smoke_attempt,
            preflight_timeout_seconds: preflight_timeout
          )
          retry
        end
        reason = preflight_timeout_reason(
          preflight_timeout: preflight_timeout,
          smoke_attempt: smoke_attempt,
          environment_available: environment_available
        )
        reason += " after harness preflight passed" if harness_preflight_passed
        reason += ". This points to the runner CLI path (container egress, proxy, auth wiring, or upstream API responsiveness). Original error: #{e.message}"
        diagnostics = e.diagnostics.merge(preflight_environment_diagnostics(agent_run, execution_environment)).merge(
          stage: "smoke_preflight", smoke_attempts: smoke_attempt, harness_preflight_passed: harness_preflight_passed)
        agent_run.log!("system", "agent_execution.preflight_diagnostics", metadata: diagnostics.merge(runner: runner))
        raise_preflight_timeout!(agent_run: agent_run, runner: runner, reason: reason, diagnostics: diagnostics)
      end

      sanitized_output = smoke_output(result, prompt)

      raise_classified_provider_state!(
        agent_run: agent_run,
        runner: runner,
        runner_candidate: command_context.runner_candidate,
        user: command_context.user,
        stdout: result[:stdout],
        stderr: result[:stderr],
        sanitized_output: sanitized_output
      )

      if result.success?
        # Keep the same precedence as the main execution path so preflight
        # retryable limits do not degrade into generic provider failures.
        if successful_exit_rate_limit_error?(sanitized_output, runner_key: runner)
          reset_at = rate_limit_reset_at(runner, sanitized_output)
          log_preflight_failure(agent_run: agent_run, runner: runner, reason: "Rate limited by #{runner} during preflight")
          raise ProviderRateLimitError.new("Rate limited by #{runner}", reset_at: reset_at)
        end

        if runner_model_not_found_error?(sanitized_output)
          raise_preflight_failure!(
            agent_run: agent_run,
            runner: runner,
            reason: "Runner model not found error: #{sanitized_output.truncate(500)}"
          )
        end

        raise_auth_expired_if_detected!(
          runner: runner,
          stdout: result[:stdout],
          stderr: result[:stderr],
          fallback_output: sanitized_output
        )
        return
      end

      # @spec RUNNER-FALLBACK-006
      # Claude reports expired OAuth in a result envelope even on exit 1.
      if RunnerSupport.runner_key_for_agent_type(runner) == "claude"
        raise_auth_expired_if_detected!(
          runner: runner,
          stdout: result[:stdout],
          stderr: result[:stderr],
          fallback_output: sanitized_output
        )
      end

      if rate_limit_error?(sanitized_output, runner_key: runner)
        reset_at = rate_limit_reset_at(runner, sanitized_output)
        log_preflight_failure(agent_run: agent_run, runner: runner, reason: "Rate limited by #{runner} during preflight")
        raise RunnerRateLimitError.new("Rate limited by #{runner}", reset_at: reset_at)
      end

      if preflight_sigkill_infra_failure?(result)
        reason = "Container unavailable during preflight (exit code #{result[:exit_code]})"
        reason += exit_annotation(result) if result[:oom_killed]
        evidence = result.data.slice(:exit_code, :container_running, :container_exit_code, :oom_killed, :memory_limit_bytes)
        raise_preflight_infra_failure!(agent_run: agent_run, runner: runner, reason: reason,
          diagnostics: evidence.merge(result[:diagnostics] || {}))
      end

      raise_preflight_failure!(agent_run: agent_run, runner: runner, reason: preflight_exit_reason(result, sanitized_output),
        diagnostics: result[:diagnostics] || {})
    rescue RunnerAuthExpiredError => e
      raise unless RunnerSupport.runner_key_for_agent_type(runner) == "claude"

      raise PreflightAuthExpiredError.new(e.message, runner: e.runner, diagnostics: e.diagnostics)
    rescue Containers::Provision::OutputAbortError => e
      detail = e.detail.to_s
      raise_classified_provider_state!(
        agent_run: agent_run,
        runner: runner,
        runner_candidate: command_context.runner_candidate,
        user: command_context.user,
        stdout: "",
        stderr: detail.presence || e.matched_output.to_s,
        sanitized_output: detail.presence || e.matched_output.to_s
      )
      if output_abort_rate_limit_error?(e, runner_key: runner)
        reset_at = rate_limit_reset_at(runner, detail.presence || e.matched_output.to_s)
        log_preflight_failure(agent_run: agent_run, runner: runner, reason: "Rate limited by #{runner} during preflight")
        raise RunnerRateLimitError.new(
          "Rate limited by #{runner}: #{detail.truncate(200).presence || e.matched_output.to_s.truncate(200)}",
          reset_at: reset_at
        )
      end

      log_preflight_failure(agent_run: agent_run, runner: runner, reason: detail.truncate(200).presence || e.message)
      raise RunnerExecutionError,
        "Runner preflight aborted on streaming event: #{detail.presence || e.matched_output}"
    rescue Containers::Provision::ExecutionError => e
      reason = "Docker exec error: #{e.message}"
      # A container that died during preflight is infrastructure failure — keep
      # it off the per-runner circuit breaker.
      if container_not_running_error?(e.message)
        raise_preflight_infra_failure!(agent_run: agent_run, runner: runner, reason: reason, diagnostics: e.diagnostics)
      end

      raise_preflight_failure!(agent_run: agent_run, runner: runner, reason: reason)
    end

    # @spec RUNNER-FALLBACK-004
    # Runs the runner smoke exec. When an OpenCode-engine CLI (OpenCode,
    # Kilocode fork) dies at startup because its state tmpfs filled up (a long
    # sibling attempt sharing the container can exhaust it — see
    # CONTAINER-RUNTIME-029), wipes and re-seeds the state dir once, then
    # retries the smoke. Session data from the failed attempt is disposable:
    # stdout/JSONL remains the source of truth.
    def execute_smoke_with_state_repair(agent_run:, execution_environment:, command_context:, runner:, preflight_timeout:, prompt:)
      command = build_command(command_context, prompt, agent_run: agent_run)
      env = command_env_for(command_context, prompt)
      preparation = command_preparation_for(command_context, prompt, agent_run: agent_run)
      attempt = 0
      loop do
        attempt += 1
        result = execution_environment.execute(
          command,
          timeout: preflight_timeout,
          idle_timeout: preflight_timeout,
          env: env,
          preparation: preparation,
          **command_stdin_options(command_context, prompt, agent_run: agent_run),
          abort_patterns: abort_patterns_for(runner)
        )
        return result if result.success? || attempt >= 2 || !runner_storage_failure?(runner, smoke_output(result, prompt))

        repair_runner_state_dir!(execution_environment, agent_run: agent_run, runner: runner)
      end
    end

    # @spec RUNNER-FALLBACK-004
    # OpenCode-engine CLIs keep local SQLite state on a size-capped tmpfs; once
    # full, every subsequent start in the container fails on WAL checkpoint.
    STORAGE_FAILURE_PATTERN = /Failed query: PRAGMA wal_checkpoint/

    # runner_key => [state dir, image seed dir] for repairable state dirs.
    RUNNER_STATE_DIRS = {
      "opencode" => [ "/home/agent/.local/share/opencode", "/opt/opencode-seed" ],
      "kilocode" => [ "/home/agent/.local/share/kilo", "/opt/kilo-seed" ]
    }.freeze

    def runner_storage_failure?(runner, output)
      RUNNER_STATE_DIRS.key?(runner.to_s) && output.to_s.match?(STORAGE_FAILURE_PATTERN)
    end

    # @spec RUNNER-FALLBACK-004
    def repair_runner_state_dir!(execution_environment, agent_run:, runner:)
      state_dir, seed_dir = RUNNER_STATE_DIRS.fetch(runner.to_s)
      # The state dir is a tmpfs mountpoint (CONTAINER-RUNTIME-029), so it
      # cannot be rm -rf'd — removing the contents works but rmdir of the
      # mountpoint fails EBUSY, which would short-circuit the seed restore.
      result = execution_environment.execute(
        [ "sh", "-c",
         "find #{state_dir} -mindepth 1 -delete && " \
         "if [ -d #{seed_dir} ]; then cp -a #{seed_dir}/. #{state_dir}/; fi" ],
        timeout: 30,
        stream: false
      )
      if result.success?
        logger.warn(
          message: "agent_execution.preflight_runner_state_repaired",
          agent_run_id: agent_run.id,
          runner: runner.to_s
        )
      else
        logger.error(
          message: "agent_execution.preflight_runner_state_repair_failed",
          agent_run_id: agent_run.id,
          runner: runner.to_s,
          exit_code: result[:exit_code]
        )
      end
    end

    def smoke_output(result, prompt)
      stdout = normalize_output_text(result[:stdout])
      stderr = normalize_output_text(result[:stderr])
      strip_prompt_echo([ stderr, stdout ].compact.join("\n").strip, prompt)
    end

    # @spec RUNNER-FALLBACK-013 RUNNER-FALLBACK-018
    def run_harness_preflight!(agent_run:, harness_provider:, runner:, execution_env:, provider_runtime:)
      result = harness_provider.preflight_check(**harness_preflight_options(harness_provider, execution_env, provider_runtime))

      diagnostics = safe_preflight_diagnostics(result)
      agent_run.log!("system", "agent_execution.preflight_diagnostics",
        metadata: diagnostics.merge(runner: runner, stage: "harness_preflight"))
      return result[:preflight]&.to_sym == :skipped ? :skipped : :performed if result[:healthy]

      if result[:error_category]&.to_sym == :rate_limited || diagnostics[:code] == "rate_limited"
        subscription_limit = result[:error_category]&.to_sym == :rate_limited || diagnostics[:limit_type] == "subscription"
        reset_at = result[:reset_at] || diagnostics[:retry_after_seconds]&.seconds&.from_now || SUBSCRIPTION_USAGE_LIMIT_BACKOFF.from_now
        reason = subscription_limit ? "Subscription usage limit reached for #{runner}" : "Rate limited by #{runner}"
        raise ProviderRateLimitError.new(
          reason,
          reset_at: reset_at,
          limit_kind: (:subscription_usage if subscription_limit),
          diagnostics: diagnostics
        )
      end

      reason = "Harness preflight failed: #{result[:reason] || 'Preflight check failed'}"
      raise_preflight_failure!(agent_run: agent_run, runner: runner, reason: reason, diagnostics: diagnostics)
    rescue AgentHarness::ConfigurationError, KeyError
      # Runner config unavailable — skip harness preflight and let the
      # smoke execution catch any real issues.
      nil
    end

    # @spec RUNNER-FALLBACK-018
    def safe_preflight_diagnostics(result)
      raw = result[:diagnostics].is_a?(Hash) ? result[:diagnostics].symbolize_keys : {}
      safe = {}
      preflight = result[:preflight].to_s
      safe[:preflight] = preflight if %w[performed skipped].include?(preflight)
      status = raw[:status].to_s
      safe[:provider_status] = status if %w[succeeded failed skipped].include?(status)
      operation = raw[:operation].to_s
      safe[:provider_operation] = operation if %w[chat cli_smoke].include?(operation)
      categories = %w[authentication authorization auth_expired billing cancelled configuration context_length
        invalid_request invalid_response transient permanent timeout unavailable rate_limited unknown unsupported]
      category = result[:error_category].to_s
      safe[:error_category] = category if categories.include?(category)
      status = raw[:http_status]
      safe[:http_status] = status if status.is_a?(Integer) && status.between?(100, 599)
      safe[:retryable] = raw[:retryable] if [ true, false ].include?(raw[:retryable])
      delay = raw[:retry_after_seconds]
      safe[:retry_after_seconds] = delay if delay.is_a?(Numeric) && delay.finite? && delay.between?(0, 86_400)
      limit_type = raw[:limit_type].to_s
      safe[:limit_type] = limit_type if %w[subscription metered_credits].include?(limit_type)
      codes = %w[authentication_error unauthorized forbidden invalid_request model_not_found timeout connection_error
        rate_limited server_error unavailable billing_unavailable cancelled connection_failed empty_response
        invalid_configuration invalid_credential invalid_tool_arguments overloaded permission_denied refusal
        context_length_exceeded service_unavailable unclassified_provider_error unsupported_capability unsupported_runtime provider_check_succeeded]
      code = raw[:code].to_s
      safe[:code] = code if codes.include?(code)
      safe[:code] = raw[:code] if raw[:code].is_a?(Integer) && raw[:code].between?(0, 999_999)
      stage = raw[:stage].to_s
      safe[:provider_stage] = stage if %w[preflight auth transport request response cli smoke provider_request request_validation provider_selection cli_execution].include?(stage)
      safe[:diagnostics_status] = safe.empty? ? "unavailable" : "available"
      safe
    end

    def preflight_environment_diagnostics(agent_run, execution_environment)
      status = execution_environment.respond_to?(:container_status) ? execution_environment.container_status : {}
      { container_id: agent_run.container_id, container_host: agent_run.container_host,
        inspection_status: status.present? ? "available" : "unavailable" }.merge(
          status.slice(:running, :exit_code, :oom_killed, :memory_limit_bytes)
        )
    end

    def harness_preflight_options(harness_provider, execution_env, provider_runtime)
      options = { env: execution_env, timeout: PREFLIGHT_TIMEOUT_SECONDS }
      supports_runtime = harness_provider.method(:preflight_check).parameters.any? do |type, name|
        type == :keyrest || (%i[key keyreq].include?(type) && name == :provider_runtime)
      end
      options[:provider_runtime] = provider_runtime if supports_runtime
      options
    end

    def preflight_timeout_seconds_for(provider_candidate, user)
      provider_entry = provider_entry_for(provider_candidate, user)
      configured_timeout = provider_entry&.runner_preflight_timeout_seconds
      return configured_timeout if configured_timeout.present?

      DIRECT_OUTBOUND_PREFLIGHT_TIMEOUT_SECONDS
    end

    # Checks if the agent run is stuck in an infinite loop by analyzing
    # recent output logs. Raises InfiniteLoopError if a loop is detected.
    def check_infinite_loop!(agent_run)
      result = AgentRuns::DetectInfiniteLoop.call(agent_run: agent_run)
      raise InfiniteLoopError, result.reason if result.loop_detected?
    end

    # Records container and worktree context at agent-run start for
    # traceability.  If a future run exhibits cross-run contamination
    # (see #905), these log entries make it possible to determine whether
    # the container/worktree was reused.
    def log_container_context(agent_run, runner)
      logger.info(
        message: "agent_execution.container_context",
        agent_run_id: agent_run.id,
        runner: runner.to_s,
        container_id: agent_run.container_id,
        worktree_path: agent_run.worktree_path
      )
    end

    def run_lid_coherence_check(agent_run:, execution_environment:)
      Lid::CoherenceCheck.call(agent_run: agent_run, container_service: execution_environment, logger: logger)
    end

    # @spec RUNNER-FALLBACK-003
    # Both pattern aborts and streaming errors need independent quota evidence.
    def output_abort_rate_limit_error?(abort_error, runner_key:)
      evidence = abort_error.detail.presence || abort_error.matched_output
      rate_limit_error?(evidence, runner_key: runner_key)
    end

    # Checks if the output indicates a rate limit error.
    def rate_limit_error?(output, runner_key:)
      return false if output.blank?

      RATE_LIMIT_PATTERNS.any? { |pattern| output.match?(pattern) } ||
        provider_quota_reset_signal?(runner_key, output)
    end

    def timeout_rate_limit_error?(output, runner_key:)
      return false if output.blank?

      TIMEOUT_RATE_LIMIT_PATTERNS.any? { |pattern| output.match?(pattern) } ||
        provider_quota_reset_signal?(runner_key, output)
    end

    def auth_expired_error?(runner, output)
      return false if output.blank?

      runner_key = RunnerSupport.runner_key_for_agent_type(runner)
      RunnerSupport.error_classification_patterns_for(runner_key, :auth_expired)
        .any? { |pattern| output.match?(pattern) }
    end

    # @spec RUNNER-FALLBACK-015
    # Codex owns the distinction between explicit provider error envelopes and
    # task-authored transcript data. In particular, MCP result content is not
    # evidence about the credential used by the Codex process.
    def raise_auth_expired_if_detected!(runner:, stdout:, stderr:, fallback_output:)
      classification = provider_auth_classification(
        runner,
        stdout: stdout,
        stderr: stderr,
        fallback_output: fallback_output
      )
      return unless classification

      raise RunnerAuthExpiredError.new(
        classification.fetch(:terminal_diagnostic),
        runner: runner,
        diagnostics: { classification_provenance: classification }
      )
    end

    def provider_auth_classification(runner, stdout:, stderr:, fallback_output:)
      if codex_runner?(runner)
        codex_provider_auth_classification(stdout: stdout, stderr: stderr)
      elsif RunnerSupport.runner_key_for_agent_type(runner) == "claude" &&
          (envelope = AgentHarness::Providers::Anthropic.parse_cli_json_envelope(stdout))
        return unless envelope[:error] == "Authentication error"

        {
          origin: "stdout",
          category: "auth_expired",
          event_path: "result",
          terminal_diagnostic: AgentRun::ErrorMessageSanitizer.call(text: envelope[:output])
        }
      elsif canonical_runner(runner) == "claude" && stderr.to_s.strip == CLAUDE_MISSING_AUTH
        { origin: "stderr", category: "auth_expired", event_path: "subscription_guard", terminal_diagnostic: CLAUDE_MISSING_AUTH }
      elsif auth_expired_error?(runner, fallback_output)
        {
          origin: "combined_output",
          category: "auth_expired",
          event_path: "provider_output",
          terminal_diagnostic: AgentRun::ErrorMessageSanitizer.call(text: fallback_output)
        }
      end
    end

    def codex_provider_auth_classification(stdout:, stderr:)
      stdout_buffer = +""
      stdout_chunk = stdout.to_s
      # Execution results are terminal snapshots rather than live chunks. Give
      # the harness a newline-delimited final fragment so its public JSONL
      # classifier can inspect a last error envelope without scanning tool data.
      stdout_chunk += "\n" unless stdout_chunk.end_with?("\n")
      stdout_result = AgentHarness::Providers::Codex.classify_output_chunk(
        stdout_chunk,
        stream: :stdout,
        stdout_buffer: stdout_buffer
      )
      if auth_classification?(stdout_result)
        return codex_auth_provenance(
          stdout_result,
          origin: "stdout",
          event_path: "error.message",
          terminal_diagnostic: codex_stdout_diagnostic(stdout)
        )
      end

      stderr_result = AgentHarness::Providers::Codex.classify_output_chunk(stderr.to_s, stream: :stderr)
      return unless auth_classification?(stderr_result)

      codex_auth_provenance(
        stderr_result,
        origin: "stderr",
        event_path: "stderr",
        terminal_diagnostic: codex_stderr_diagnostic(stderr)
      )
    end

    def auth_classification?(classification)
      classification&.fetch(:reason, nil)&.to_sym == :auth_expired
    end

    CODEX_DIAGNOSTIC_MAX_LINES = 256

    def codex_stdout_diagnostic(stdout)
      stdout_buffer = +""
      stdout.to_s.each_line do |line|
        classification = AgentHarness::Providers::Codex.classify_output_chunk(
          line,
          stream: :stdout,
          stdout_buffer: stdout_buffer
        )
        return sanitized_codex_diagnostic(line) if auth_classification?(classification)
      end

      terminal_fragment = stdout_buffer.dup
      classification = AgentHarness::Providers::Codex.classify_output_chunk(
        "#{terminal_fragment}\n",
        stream: :stdout,
        stdout_buffer: +""
      )
      return sanitized_codex_diagnostic(terminal_fragment) if auth_classification?(classification)

      "Codex reported auth_expired on stdout"
    end

    def codex_stderr_diagnostic(stderr)
      diagnostic = codex_matching_stderr_span(stderr.to_s.lines.last(CODEX_DIAGNOSTIC_MAX_LINES))
      return "Codex reported auth_expired on stderr" unless diagnostic

      sanitized_codex_diagnostic(diagnostic)
    end

    # The harness deliberately exposes classification rather than its internal
    # pattern details. A classified stream has no higher-priority category, so
    # prefixes and suffixes can locate the first matching diagnostic span.
    def codex_matching_stderr_span(lines)
      finish = earliest_codex_auth_span_end(lines)
      start = latest_codex_auth_span_start(lines, finish) if finish
      finish = extend_codex_auth_span(lines, finish) if start
      lines[start..finish].join if start
    end

    # The minimal classified span may end before an adjacent, independently
    # classified provider code. Retain that evidence without absorbing later
    # stderr that the harness does not classify as an auth diagnostic.
    def extend_codex_auth_span(lines, finish)
      while lines[finish + 1] && auth_classification?(codex_stderr_classification(lines[finish + 1]))
        finish += 1
      end
      finish
    end

    def latest_codex_auth_span_start(lines, finish)
      binary_search_codex_span(0, lines.size - 1) do |index|
        auth_classification?(codex_stderr_classification(lines[index..finish].join))
      end
    end

    def earliest_codex_auth_span_end(lines)
      binary_search_codex_span(0, lines.size - 1, find_last: false) do |index|
        auth_classification?(codex_stderr_classification(lines[..index].join))
      end
    end

    def binary_search_codex_span(low, high, find_last: true, &)
      match = nil
      while low <= high
        middle = (low + high) / 2
        if yield(middle)
          match = middle
          find_last ? low = middle + 1 : high = middle - 1
        else
          find_last ? high = middle - 1 : low = middle + 1
        end
      end
      match
    end

    def codex_stderr_classification(text)
      AgentHarness::Providers::Codex.classify_output_chunk(text, stream: :stderr)
    end

    def sanitized_codex_diagnostic(output)
      AgentRun::ErrorMessageSanitizer.call(text: output.to_s).truncate(500)
    end

    def codex_auth_provenance(classification, origin:, event_path:, terminal_diagnostic: nil)
      {
        origin: origin,
        category: classification.fetch(:reason).to_s,
        event_path: event_path,
        terminal_diagnostic: terminal_diagnostic.presence || "Codex reported #{classification.fetch(:reason)} on #{origin}"
      }
    end

    QUOTA_ERROR_MAX_OUTPUT_LENGTH = 500
    SUCCESS_RATE_LIMIT_MAX_OUTPUT_LENGTH = 500

    # Detects runner-level credit/quota exhaustion errors surfaced as
    # agent output. Used in the successful-exit-code path to catch cases
    # where a runner (e.g. OpenRouter) returns a billing error as the
    # only stdout content with exit code 0.
    #
    # Real billing/quota errors are short standalone messages. If the
    # sanitized output exceeds QUOTA_ERROR_MAX_OUTPUT_LENGTH, the agent
    # clearly produced substantial work and should not be misclassified
    # as a quota error even if a pattern substring appears in structured
    # output (e.g. JSONL streaming events containing rspec test names).
    def insufficient_credits_error?(output)
      return false if output.blank?
      return false if output.length > QUOTA_ERROR_MAX_OUTPUT_LENGTH

      RunnerSupport.aggregated_error_classification_patterns(:quota)
        .any? { |pattern| output.match?(pattern) }
    end

    # @spec RUNNER-FALLBACK-006
    # The harness owns provider-specific envelope parsing and model-rejection
    # semantics.  Keep Paid's role to applying the returned classification to
    # runner state, before any diagnostic truncation can discard the signal.
    def raise_classified_provider_state!(agent_run:, runner:, runner_candidate:, user:, stdout:, stderr:, sanitized_output:)
      if claude_session_limit_error?(runner, stdout, stderr)
        reset_at = rate_limit_reset_at(runner, sanitized_output)
        raise ProviderRateLimitError.new("Rate limited by #{runner}", reset_at: reset_at)
      end

      if insufficient_credits_error?(sanitized_output)
        raise_credit_exhausted!(agent_run: agent_run, runner: runner)
      end

      rejection = codex_model_rejection(runner, runner_candidate, user, stdout: stdout, stderr: stderr)
      return unless rejection

      raise RunnerModelRejectedError.new(
        "Runner model rejected by #{runner}: #{rejection.fetch(:model, 'configured model')}",
        model_id: rejection[:model]
      )
    end

    # @spec RUNNER-FALLBACK-007, RUNNER-FALLBACK-009
    def recover_rejected_model(agent_run, runner_candidate, user_settings, model_id:)
      return false if agent_run.explicit_model_request?

      runner = resolved_runner_for(runner_candidate, user_settings.user)
      return false unless runner.persisted? && model_id.present?

      @model_recoveries ||= {}
      seconds = resolve_max_execution_seconds(agent_run, user_settings)
      recovery = @model_recoveries[runner.id] ||= Runners::ModelRecovery.new(
        agent_run: agent_run, runner: runner,
        tier: requested_tier_for(agent_run) || "mid",
        deadline: seconds && (agent_run.started_at || Time.current) + seconds
      )
      result = with_periodic_heartbeat("model_recovery", runner.runner_key, agent_run: agent_run) do
        recovery.call(rejected_model_id: model_id)
      end
      return false unless result.success?

      @resolved_tier_model_cache = {}
      @harness_plan_cache = {}
      @runner_entry_cache = {}
      true
    end

    def claude_session_limit_error?(runner, stdout, stderr)
      return false unless RunnerSupport.runner_key_for_agent_type(runner) == "claude"

      [ stdout, stderr ].any? do |output|
        envelope = AgentHarness::Providers::Anthropic.parse_cli_json_envelope(output)
        envelope&.fetch(:error, nil) == "Rate limit exceeded"
      end
    end

    def codex_model_rejection(runner, runner_candidate, user, stdout:, stderr:)
      return unless RunnerSupport.runner_key_for_agent_type(runner) == "codex"

      AgentHarness::Providers::Codex.classify_model_rejection_from_result(
        stdout: stdout, stderr: stderr,
        configured_model: runner_runtime_model(runner_candidate, user)
      )
    end

    # Detects short standalone rate-limit responses that some providers surface
    # with exit code 0. We intentionally use the stricter timeout patterns here
    # instead of the broader execution-failure matcher so substantial agent
    # output that merely discusses rate limits is not reclassified as a
    # provider failure.
    def successful_exit_rate_limit_error?(output, runner_key:)
      standalone_rate_limit_signal(output, runner_key: runner_key).present?
    end

    def standalone_rate_limit_signal(output, runner_key:)
      return nil if output.blank?

      normalized_output = normalize_output_text(output)
      if normalized_output.length <= SUCCESS_RATE_LIMIT_MAX_OUTPUT_LENGTH &&
          timeout_rate_limit_error?(normalized_output, runner_key: runner_key)
        return normalized_output
      end

      normalized_output.each_line.map(&:strip).find do |line|
        line.present? &&
          line.length <= SUCCESS_RATE_LIMIT_MAX_OUTPUT_LENGTH &&
          timeout_rate_limit_error?(line, runner_key: runner_key)
      end
    end

    def provider_quota_reset_signal?(runner_key, output)
      provider_quota_error?(output) && parsed_rate_limit_reset_at(runner_key, output).present?
    end

    def provider_quota_error?(output)
      return false if output.blank?

      RunnerSupport.aggregated_error_classification_patterns(:quota)
        .any? { |pattern| output.match?(pattern) }
    end

    MODEL_NOT_FOUND_MAX_OUTPUT_LENGTH = 1000

    MODEL_NOT_FOUND_PATTERNS = [
      /ProviderModelNotFoundError/i,
      /Error:\s*Model not found:/i
    ].freeze

    # Matches CLI version errors that indicate the configured model requires a
    # newer version of the runner CLI — deterministic until the CLI is upgraded.
    CLI_VERSION_OUTDATED_PATTERN = /requires a newer version of/i

    MODEL_NOT_FOUND_NOISE_LINE_PATTERNS = [
      %r{\A\s*at\s+.+\z},
      %r{\A\s*file://.+\z},
      %r{\A\s*/.+:\d+:\d+\)?\z},
      /\A\s*\^+\s*\z/
    ].freeze

    # Returns true when the error message indicates a deterministic configuration
    # error — a bad model id or an outdated CLI version — that will fail
    # identically on every retry until the config is fixed. These errors should
    # not trip the transient per-runner circuit breaker.
    def deterministic_runner_config_error?(message)
      return false if message.blank?

      return true if CLI_VERSION_OUTDATED_PATTERN.match?(message)

      MODEL_NOT_FOUND_PATTERNS.any? { |pattern| message.match?(pattern) }
    end

    def runner_model_not_found_error?(output)
      return false if output.blank?

      signal = strip_model_not_found_noise(output)
      return false if signal.length > MODEL_NOT_FOUND_MAX_OUTPUT_LENGTH

      MODEL_NOT_FOUND_PATTERNS.any? { |pattern| signal.match?(pattern) }
    end

    def strip_model_not_found_noise(output)
      output.each_line.reject { |line| model_not_found_noise_line?(line) }.join
    end

    def model_not_found_noise_line?(line)
      normalized_line = line.to_s.strip
      return false if normalized_line.blank?

      MODEL_NOT_FOUND_NOISE_LINE_PATTERNS.any? { |pattern| normalized_line.match?(pattern) }
    end

    def strip_prompt_echo(output, prompt)
      output = normalize_output_text(output)
      prompt = normalize_output_text(prompt)

      return output if output.blank? || prompt.blank?

      sanitized_output = output.gsub(prompt, "")
      prompt_lines = prompt.each_line.map { |line| normalize_output_line(line, strip_prompt_prefixes: true) }.reject(&:blank?).to_set

      sanitized_output.each_line.filter_map do |line|
        normalized_line = normalize_output_line(line, strip_prompt_prefixes: true)
        next if normalized_line.blank? || prompt_lines.include?(normalized_line)

        line.rstrip
      end.join("\n").strip
    end

    def normalize_output_line(line, strip_prompt_prefixes: false)
      normalized_line = line.to_s.strip
      if strip_prompt_prefixes
        normalized_line = normalized_line.sub(/\A(?:user|assistant|system)\s*[:|-]?\s*/i, "")
        normalized_line = normalized_line.sub(/\A(?:>\s*)+/, "")
      end

      normalized_line.gsub(/\s+/, " ")
    end

    include OutputSanitizer

    def recent_timeout_output(agent_run, since:, prompt:, runner_key: nil)
      return [ "", 0 ] if since.blank?

      chunks = agent_run.agent_run_logs
        .where(log_type: %w[stdout stderr])
        .where("created_at >= ?", since)
        .order(created_at: :desc, id: :desc)
        .limit(TIMEOUT_RATE_LIMIT_LOG_LIMIT)
        .pluck(:log_type, :content)

      # Docker can split one JSONL event across multiple stdout writes.
      if runner_key.to_s == "opencode"
        stdout, stderr = chunks.reverse.partition { |type, _| type == "stdout" }
        transcript = stdout.map(&:last).join
        evidence = [ redact_opencode_agent_content(transcript), stderr.map(&:last).join(" ") ].join("\n")
        return [ strip_prompt_echo(evidence, prompt), chunks.sum { |_, content| content.length } ]
      end

      # Precompute normalized prompt lines once rather than re-parsing per chunk.
      normalized_prompt = normalize_output_text(prompt)
      prompt_lines = if normalized_prompt.present?
        normalized_prompt.each_line.map do |line|
          normalize_output_line(line, strip_prompt_prefixes: true)
        end.reject(&:blank?).to_set
      else
        Set.new
      end

      # Strip agent-authored content (command I/O, narration) once per chunk
      # before pattern matching so a timed-out agent that read, edited, or
      # discussed a file mentioning a trigger phrase is not reclassified as a
      # rate limit.
      normalized_chunks = chunks.filter_map do |_, chunk|
        prepared = redact_tool_output_for_classification(runner_key, chunk)
        stripped = strip_prompt_echo_with(prepared, prompt, normalized_prompt, prompt_lines).strip
        next if stripped.blank?

        stripped
      end

      # Join chunks with spaces so patterns can match across chunk
      # boundaries (e.g. "Free tier" + " limit reached"). A keyword split
      # mid-word across chunks (e.g. "quo" + "ta exceeded") would produce
      # "quo ta exceeded" and miss the match — acceptably unlikely in practice.
      output = normalized_chunks.reverse.join(" ")
      [ output, output.length ]
    end

    # Variant of strip_prompt_echo that accepts precomputed prompt data
    # to avoid re-parsing per chunk in hot loops.
    def strip_prompt_echo_with(output, prompt, normalized_prompt, prompt_lines)
      output = normalize_output_text(output)
      return output if output.blank? || normalized_prompt.blank?

      sanitized_output = output.gsub(prompt, "")
      sanitized_output.each_line.filter_map do |line|
        normalized_line = normalize_output_line(line, strip_prompt_prefixes: true)
        next if normalized_line.blank? || prompt_lines.include?(normalized_line)

        line.rstrip
      end.join("\n").strip
    end

    # Returns true when the runner executes via the Codex harness provider.
    # Codex streams its CLI transcript as JSONL on stdout, embedding the
    # verbatim shell commands it runs and their output — including the
    # contents of any file it reads or patches.
    def codex_runner?(runner_key)
      return false if runner_key.blank?

      RunnerSupport.harness_runner_key_for(
        RunnerSupport.runner_key_for_agent_type(runner_key)
      ).to_sym == :codex
    rescue AgentHarness::ConfigurationError, KeyError
      false
    end

    # Strips agent-authored content from Codex JSONL output so only the
    # provider's own error channels (explicit `error`/`turn.failed` events and
    # stderr) drive rate-limit, quota, auth, and model-not-found classification.
    #
    # Without this, an agent that reads, edits, or merely talks about a file
    # mentioning a trigger phrase (e.g. this file, which defines the
    # rate-limit patterns) is misclassified as a provider failure. The two
    # agent-authored vectors are blanked per Codex item type:
    #   * command_execution -> `command` (the shell line, e.g. a grep query or
    #     apply_patch heredoc) and `aggregated_output` (file/command output)
    #   * agent_message      -> `text` (the agent's own narration)
    # Error payloads, event structure, and non-JSON stderr lines are preserved.
    #
    # OpenCode emits tool results and narration as separate JSONL events.
    def redact_tool_output_for_classification(runner_key, text)
      return text if text.blank?
      return redact_opencode_agent_content(text) if runner_key.to_s == "opencode"
      return text unless codex_runner?(runner_key)

      redact_codex_agent_authored_content(text)
    end

    # @spec RUNNER-FALLBACK-003
    def redact_opencode_agent_content(text)
      text.each_line.reject do |line|
        event = JSON.parse(line)
        event.is_a?(Hash) && %w[tool_use text].include?(event["type"])
      rescue JSON::ParserError
        false
      end.join
    end

    def redact_codex_agent_authored_content(text)
      text.each_line.map { |line| redact_codex_jsonl_line(line) }.join
    end

    # Codex item types whose fields carry agent-authored content (not provider
    # errors), mapped to the fields to blank on that item.
    CODEX_AGENT_AUTHORED_FIELDS = {
      "command_execution" => %w[command aggregated_output],
      "agent_message" => %w[text],
      "mcp_tool_call" => %w[arguments result error]
    }.freeze

    def redact_codex_jsonl_line(line)
      stripped = line.strip
      return line if stripped.empty?

      event = JSON.parse(stripped)
      return line unless event.is_a?(Hash) || event.is_a?(Array)

      blank_codex_agent_authored_fields!(event)
      line.end_with?("\n") ? "#{JSON.generate(event)}\n" : JSON.generate(event)
    rescue JSON::ParserError
      line
    end

    # Walks the (possibly payload-wrapped) event tree and blanks the
    # agent-authored fields for any Codex item it finds.
    def blank_codex_agent_authored_fields!(node)
      case node
      when Hash
        CODEX_AGENT_AUTHORED_FIELDS.fetch(node["type"], []).each do |field|
          node[field] = "" if node.key?(field)
        end
        node.each_value { |value| blank_codex_agent_authored_fields!(value) }
      when Array
        node.each { |element| blank_codex_agent_authored_fields!(element) }
      end
      node
    end

    def rate_limit_reset_at(runner_key, output)
      RunnerSupport.rate_limit_reset_at(harness_provider_for(runner_key), output)
    end

    def parsed_rate_limit_reset_at(runner_key, output)
      provider = harness_provider_for(runner_key)
      provider.parse_rate_limit_reset(output.to_s) ||
        provider.parse_rate_limit_reset(RunnerSupport.normalized_rate_limit_reset_text(output))
    rescue AgentHarness::ConfigurationError, KeyError
      nil
    end

    def harness_provider_for(runner_key)
      app_runner_key = RunnerSupport.runner_key_for_agent_type(runner_key)
      harness_key = RunnerSupport.harness_runner_key_for(app_runner_key).to_sym
      AgentHarness.provider(harness_key)
    end

    def abort_patterns_for(runner)
      RunnerSupport.error_classification_patterns_for(RunnerSupport.runner_key_for_agent_type(runner), :abort)
    end

    def track_harness_tokens(agent_run, runner_candidate, runner_key, user, result, execution_started_at, requested_model: nil)
      response =
        begin
          parse_harness_response(runner_candidate, runner_key, user, result, execution_started_at)
        rescue => e
          logger.warn(
            message: "agent_execution.token_usage_parse_failed",
            agent_run_id: agent_run.id,
            runner: runner_key.to_s,
            error_class: e.class.name,
            error: e.message
          )
          return
        end

      AgentRuns::TrackHarnessTokens.call(
        agent_run: agent_run,
        response: response,
        proxy_scope: token_usage_scope_for_attempt(agent_run, execution_started_at),
        requested_model: requested_model
      )
      response
    end

    # A runtime request is not proof of provider execution, and agent-harness
    # copies Paid's own configured runtime model into response.model. Only
    # facts the harness parsed out of the CLI output count as reported
    # evidence, so a missing report stays explicitly unconfirmed instead of
    # borrowing the planned model.
    # @spec RUNNER-FALLBACK-023
    def harness_identity_for(response)
      metadata = harness_response_metadata(response)
      reported_model = metadata[:model]
      reported_effort = metadata[:reasoning_effort]
      {
        harness_model_id: reported_model.presence,
        harness_model_status: reported_model.present? ? "confirmed" : "unconfirmed",
        harness_reasoning_effort: reported_effort.presence,
        harness_reasoning_effort_status: reported_effort.present? ? "confirmed" : "unconfirmed"
      }.compact
    end

    def harness_response_metadata(response)
      return {} unless response.respond_to?(:metadata)

      metadata = response.metadata
      return {} unless metadata.respond_to?(:to_h)

      metadata.to_h.symbolize_keys
    end

    def token_usage_scope_for_attempt(agent_run, execution_started_at)
      scope = agent_run.token_usages
      return scope unless execution_started_at

      scope.where("created_at >= ?", execution_started_at)
    end

    def parse_harness_response(runner_candidate, runner_key, user, result, execution_started_at)
      harness_provider = harness_response_provider(runner_candidate, runner_key, user)
      response = harness_provider.parse_container_output(
        stdout: result[:stdout],
        stderr: result[:stderr],
        exit_code: result[:exit_code],
        duration: harness_duration(execution_started_at)
      )
      response
    end

    def harness_response_provider(runner_candidate, runner_key, user)
      app_runner_key = RunnerSupport.runner_key_for_agent_type(runner_key)
      harness_key = RunnerSupport.harness_runner_key_for(app_runner_key).to_sym
      klass = AgentHarness.provider_class(harness_key)
      config = harness_response_config(harness_key, runner_candidate, user)
      # Pass a no-op executor to satisfy runners whose initializer requires
      # one for execution. This instance is only used for parse_response, so
      # the executor is never invoked.
      klass.new(executor: NULL_EXECUTOR, config: config)
    end

    def preflight_provider_for(command_context)
      harness_response_provider(
        command_context.runner_candidate,
        command_context.runner,
        command_context.user
      )
    end

    # Returns an instantiated harness provider if it supports preflight_check,
    # or nil when config is unavailable.  Callers reuse the returned instance
    # to avoid double-instantiation overhead.
    def preflight_provider_instance(command_context)
      provider = preflight_provider_for(command_context)
      return nil unless provider.respond_to?(:preflight_check)
      return nil if provider.method(:preflight_check).owner == AgentHarness::Providers::Base

      provider
    rescue AgentHarness::ConfigurationError, KeyError
      nil
    end

    def runner_preflight_prompt_for(runner_key)
      harness_provider = harness_provider_for(runner_key)
      harness_provider.class.smoke_test_contract&.fetch(:prompt, nil).presence || "Reply with exactly OK."
    rescue AgentHarness::ConfigurationError, KeyError
      "Reply with exactly OK."
    end

    def log_preflight_failure(agent_run:, runner:, reason:)
      logger.warn(
        message: "agent_execution.preflight_failed",
        runner: runner,
        agent_run_id: agent_run.id,
        reason: reason
      )
    end

    # Surfaces exit-137 diagnostics inline so the run's error_message explains
    # a bare SIGKILL with the container state we already inspected.
    def exit_annotation(result)
      return "" unless result.respond_to?(:[])

      if result[:oom_killed]
        limit = result[:memory_limit_bytes].to_i
        return " (container OOM-killed; memory limit #{(limit / 1024.0**3).round(1)} GB)" if limit.positive?

        return " (container OOM-killed)"
      end

      return "" unless sigkill_exit?(result)

      details = []
      limit = result[:memory_limit_bytes].to_i
      if limit.positive?
        details << "container OOM not reported; configured memory limit #{(limit / 1024.0**3).round(1)} GB"
      end
      details << "container_running=#{result[:container_running]}" unless result[:container_running].nil?
      suffix = details.present? ? "; #{details.join(', ')}" : ""

      " (process killed by SIGKILL#{suffix})"
    end

    def preflight_exit_reason(result, sanitized_output)
      if sanitized_output.present?
        "Agent exited with code #{result[:exit_code]}#{exit_annotation(result)}: #{sanitized_output.truncate(500)}"
      else
        base = "No output before exit code #{result[:exit_code]}."
        annotation = exit_annotation(result)
        annotation.present? ? "#{base}#{annotation}" : "#{base} Check proxy configuration, auth, and network policy."
      end
    end

    def sigkill_exit?(result)
      result.respond_to?(:[]) && result[:exit_code].to_i == 137
    end

    # A preflight SIGKILL is an infrastructure failure only when the container
    # itself was lost — OOM-killed, stopped, or no longer inspectable (the "No
    # such container" case). When the container is still running the preflight
    # process was killed in isolation (e.g. a runner whose model crashes its
    # own smoke check), which is a per-runner fault: it must stay on the normal
    # preflight failure path so record_runner_failure can open the circuit
    # breaker instead of being bypassed on every attempt.
    def preflight_sigkill_infra_failure?(result)
      sigkill_exit?(result) && container_lost_after_exit?(result)
    end

    def container_lost_after_exit?(result)
      return true if result[:oom_killed]

      result[:container_running] != true
    end

    def raise_preflight_failure!(agent_run:, runner:, reason:, diagnostics: {})
      log_preflight_failure(agent_run: agent_run, runner: runner, reason: reason)
      raise RunnerExecutionError.new("Preflight check failed: #{reason}", diagnostics: diagnostics)
    end

    def raise_preflight_timeout!(agent_run:, runner:, reason:, diagnostics: {})
      log_preflight_failure(agent_run: agent_run, runner: runner, reason: reason)
      raise PreflightTimeoutError.new("Preflight check failed: #{reason}", diagnostics: diagnostics)
    end

    def smoke_retry_environment_available?(agent_run, execution_environment, container_id:)
      agent_run.reload.container_id == container_id && execution_environment.container_running?
    rescue ActiveRecord::RecordNotFound
      false
    end

    def preflight_timeout_reason(preflight_timeout:, smoke_attempt:, environment_available:)
      return "Runner smoke preflight timed out after #{preflight_timeout}s on both attempts" if smoke_attempt > 1

      reason = "Runner smoke preflight timed out after #{preflight_timeout}s after 1 attempt"
      reason += " because the execution environment is unavailable" unless environment_available
      reason
    end

    def raise_preflight_infra_failure!(agent_run:, runner:, reason:, diagnostics: {})
      log_preflight_failure(agent_run: agent_run, runner: runner, reason: reason)
      raise PreStartInfrastructureError.new("Preflight check failed: #{reason}", diagnostics: diagnostics)
    end

    # True when an error message indicates the container is gone (died, stopped,
    # or was removed). Such failures are infrastructure, not runner faults.
    def container_not_running_error?(message)
      message.to_s.match?(Containers::CONTAINER_NOT_RUNNING_PATTERN)
    end

    # @spec RUNNER-FALLBACK-013
    # Treat credit/quota exhaustion as a rate-limit-equivalent: mark the
    # runner unavailable for INSUFFICIENT_CREDITS_BACKOFF so subsequent
    # agent runs skip it instantly instead of burning preflight seconds
    # rediscovering the same empty balance. The existing
    # Notifications::Rules::RunnerQuotaExhausted rule picks this up via
    # runner_state.rate_limited? once the warning threshold elapses,
    # alerting the user to top up funds. Called from both the preflight
    # and main-execution paths, so it does not assume a preflight context.
    def raise_credit_exhausted!(agent_run:, runner:)
      reset_at = INSUFFICIENT_CREDITS_BACKOFF.from_now
      logger.warn(
        message: "agent_execution.credit_exhausted",
        runner: runner,
        agent_run_id: agent_run.id,
        reset_at: reset_at.iso8601
      )
      raise ProviderRateLimitError.new(
        "Runner credit/quota exhausted for #{runner}",
        reset_at: reset_at,
        limit_kind: :metered_credit
      )
    end

    def harness_response_config(harness_key, runner_candidate, user)
      config = AgentHarness.build_config(harness_key)
      config.externally_sandboxed = true
      config.model = runner_runtime_model(runner_candidate, user)
      config
    end

    def attempt_run_info(resolved_run_info, error)
      identity = error.harness_identity if error.respond_to?(:harness_identity)
      resolved_run_info.merge(identity || {})
    end

    def harness_duration(execution_started_at)
      return 0.0 unless execution_started_at

      Time.current - execution_started_at
    end

    def runner_runtime_model(runner_candidate, user)
      runner_entry_for(runner_candidate, user)&.agent_harness_runner_runtime&.model
    end

    def review_threads_already_addressed?(stdout:, stderr:, prompt:)
      signal_present?(strip_prompt_echo(stdout, prompt)) ||
        signal_present?(strip_prompt_echo(stderr, prompt))
    end

    def signal_present?(output)
      marker = Prompts::BuildForPr::ALREADY_ADDRESSED_MARKER
      output.to_s.each_line.any? { |line| line.strip == marker }
    end

    # Runs a block while sending periodic heartbeats from the activity's
    # execution thread. The activity context is thread/fiber-local, so
    # heartbeats must be emitted from the calling thread — not a background
    # thread. We therefore run the wrapped work in a background thread and
    # heartbeat from the calling (activity) thread while waiting for it to
    # complete.
    #
    # The interval (default 30s) is well under the 120s heartbeat timeout
    # configured on the workflow side, giving plenty of margin.
    # @spec TEMPORAL-ORCHESTRATION-034
    HEARTBEAT_INTERVAL = 30
    HEARTBEAT_RPC_TIMEOUT = 10

    def with_periodic_heartbeat(
      *details,
      interval: HEARTBEAT_INTERVAL,
      agent_run: nil,
      on_cancellation: nil,
      on_heartbeat_failure: nil
    )
      context = Temporalio::Activity::Context.current_or_nil
      return yield unless context

      tenant_account_id = Current.account&.id

      # Wrap the worker thread in Rails executor and ActiveRecord connection
      # pool management. The executor handles autoloading/reloading; the
      # with_connection block scopes the worker thread's DB connection and
      # returns it to the pool when the run finishes.
      #
      # NOTE: this connection is intentionally held for the full duration of
      # the run, not just discrete writes. The wrapped work streams agent
      # output to the DB on every chunk (Containers::Provision#log_output),
      # so a tighter scope would either thrash the pool (checkout/checkin per
      # chunk) or drop the per-connection tenant RLS context that
      # TenantContext sets via `SET paid.current_account_id`. This worker
      # thread therefore runs concurrently with the activity's main thread and
      # consumes a second connection per in-flight run — accounted for in
      # Paid::TemporalWorkerConfig#agent_heartbeat_connections when sizing the
      # pool. Do not narrow this scope without also batching the streaming
      # writes and re-applying tenant context across reconnects.
      worker = Thread.new do
        executor = Rails.application.executor if defined?(Rails) && Rails.respond_to?(:application) && Rails.application.respond_to?(:executor)
        work = proc { yield }

        db_scoped = proc do
          if defined?(ActiveRecord::Base) && ActiveRecord::Base.respond_to?(:connection_pool)
            ActiveRecord::Base.connection_pool.with_connection { work.call }
          else
            work.call
          end
        end

        tenant_scoped = proc do
          if tenant_account_id
            tenant_account = TenantContext.with_system_access { Account.find_by(id: tenant_account_id) }
            if tenant_account
              TenantContext.with(tenant_account, &db_scoped)
            else
              TenantContext.with_system_access(&db_scoped)
            end
          else
            TenantContext.with_system_access(&db_scoped)
          end
        end

        if executor
          executor.wrap(&tenant_scoped)
        else
          tenant_scoped.call
        end
      end
      worker.report_on_exception = false
      canceled = false
      interrupted = false
      heartbeat_delivered = false
      begin
        # Periodically heartbeat while the worker thread is still running.
        until worker.join(interval)
          record_heartbeat_submission_started(agent_run, details) unless heartbeat_delivered
          begin
            deliver_heartbeat(context, details)
          rescue Temporalio::Error::AsyncActivityCanceledError => error
            next unless error.details.cancel_requested?

            canceled = true
            cancel_worker(on_cancellation, agent_run, details)
            raise Temporalio::Error::CanceledError.new(error.message), cause: error
          rescue Temporalio::Error::CanceledError
            canceled = true
            cancel_worker(on_cancellation, agent_run, details)
            raise
          rescue StandardError => error
            record_heartbeat_delivery_failure(agent_run, details, error)
            interrupted = true
            cancel_worker(on_heartbeat_failure, agent_run, details)
            raise
          end
          record_heartbeat_delivered(agent_run, details) unless heartbeat_delivered
          heartbeat_delivered = true
          begin
            check_infinite_loop!(agent_run) if agent_run && !%w[preflight post_run_bookkeeping].include?(details.first)
          rescue InfiniteLoopError
            # Mark as interrupted so the ensure block terminates the
            # worker instead of joining it (which would re-raise the
            # worker's Interrupt and mask InfiniteLoopError).
            interrupted = true
            raise
          rescue StandardError
            # Best-effort; next iteration will retry.
          end
        end
      ensure
        # On cancellation, give the worker a short window to finish rather
        # than blocking indefinitely — this allows the activity to shut
        # down promptly during worker shutdown or workflow cancellation.
        if canceled
          wait_for_worker(worker)
          if worker.alive?
            # Use Thread#raise instead of Thread#kill so that ensure blocks
            # in the worker (e.g., Docker exec teardown) still execute.
            worker.raise(Interrupt)
            wait_for_worker(worker)
            # Last resort if the thread is stuck in an uninterruptible call.
            worker.kill if worker.alive?
          end
        elsif interrupted
          worker.raise(Interrupt) if worker.alive?
          # Poll instead of worker.join — Interrupt inherits from
          # SignalException (not StandardError), so Thread#join can
          # propagate it to the calling thread and mask the
          # InfiniteLoopError already in flight. Thread#value has the
          # same issue. Polling with alive? avoids both problems.
          wait_for_worker(worker)
          worker.kill if worker.alive?
        else
          worker.join
        end
      end

      # Thread#value re-raises the original exception with its backtrace
      # intact, unlike manual capture-and-reraise which replaces the
      # backtrace with this method's call site. Skip when the worker was
      # intentionally interrupted (infinite loop) — re-raising the
      # Interrupt would mask the InfiniteLoopError already propagating.
      worker.value unless interrupted
    end

    def record_heartbeat_submission_started(agent_run, details)
      return unless agent_run

      logger.info(
        message: "agent_execution.heartbeat_submission_started",
        agent_run_id: agent_run.id,
        stage: details.first.to_s
      )
    end

    def deliver_heartbeat(context, details)
      context.heartbeat(*details)
      Paid.temporal_worker_client
        .async_activity_handle(context.info.task_token)
        .heartbeat(
          *details,
          rpc_options: Temporalio::Client::RPCOptions.new(timeout: HEARTBEAT_RPC_TIMEOUT)
        )
    end

    def wait_for_worker(worker, timeout: 5)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      sleep(0.05) while worker.alive? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    end

    def record_heartbeat_delivered(agent_run, details)
      return unless agent_run

      logger.info(
        message: "agent_execution.heartbeat_delivered",
        agent_run_id: agent_run.id,
        stage: details.first.to_s
      )
    end

    def record_heartbeat_delivery_failure(agent_run, details, error)
      logger.warn(
        message: "agent_execution.heartbeat_delivery_failed",
        agent_run_id: agent_run&.id,
        stage: details.first.to_s,
        error_class: error.class.name
      )
    end

    def cancel_worker(callback, agent_run, details)
      callback&.call
    rescue StandardError => error
      logger.warn(
        message: "agent_execution.heartbeat_cancellation_failed",
        agent_run_id: agent_run&.id,
        stage: details.first.to_s,
        error_class: error.class.name
      )
    end

    # @spec RUNNER-FALLBACK-002
    def build_command(command_context, prompt, agent_run: nil)
      runner_entry = runner_entry_for(command_context.runner_candidate, command_context.user)
      runner_key = canonical_runner(command_context.runner)

      if runner_entry&.agent_harness_runtime?
        harness_runtime_command(runner_entry, prompt, agent_run: agent_run)
      elsif runner_entry&.requires_direct_outbound?
        plan = harness_execution_plan_for(command_context.runner, prompt, runner_entry: runner_entry, user: command_context.user, agent_run: agent_run)
        runner_entry.direct_outbound_exec_command(command_prefix: plan.command[0..-2], prompt: plan.command.last)
      elsif runner_entry&.api_key?
        plan = harness_execution_plan_for(command_context.runner, prompt, runner_entry: runner_entry, user: command_context.user, agent_run: agent_run)
        api_key_auth_command(runner_entry, plan.command[0..-2], plan.command.last)
      elsif RunnerSupport.subscription_auth_unset_vars_for(runner_key).any?
        plan = harness_execution_plan_for(command_context.runner, prompt, runner_entry: runner_entry, user: command_context.user, agent_run: agent_run)
        subscription_auth_command(runner_key, plan.command[0..-2], plan.command.last)
      else
        plan = harness_execution_plan_for(command_context.runner, prompt, runner_entry: runner_entry, user: command_context.user, agent_run: agent_run)
        plan.command[0..-2] + [ plan.command.last ]
      end
    end

    # Builds a harness execution plan for a runner identified by its
    # app-level key. Delegates command construction to agent-harness so
    # runner CLI flag semantics are owned upstream.
    #
    # The plan is cached per (runner_key, prompt, harness_runtime?,
    # effective_mcp_servers) tuple so that multiple branches within
    # build_command can share the same capture without re-running the
    # harness provider. The boolean discriminator ensures calls with
    # and without a runner_entry that has an
    # agent_harness_runner_runtime are never conflated. The MCP
    # servers are included so that a later execution on the same
    # activity instance with a different MCP setup does not reuse a
    # stale plan.
    def harness_execution_plan_for(runner_key, prompt, runner_entry: nil, user: nil, agent_run: nil)
      @harness_plan_cache ||= {}
      runtime = selected_runner_runtime(runner_entry || runner_key, user, agent_run)
      cache_key = [
        runner_key,
        prompt,
        runtime_cache_key(runtime),
        @effective_mcp_servers,
        disable_codex_apps_for_review_goal?(runner_key, agent_run)
      ]
      return @harness_plan_cache[cache_key] if @harness_plan_cache.key?(cache_key)

      options = { dangerous_mode: true }
      options[:mcp_servers] = @effective_mcp_servers if @effective_mcp_servers&.any?

      plan = if runner_entry
        Runners::HarnessExecutionPlan.call(
          runner: runner_entry,
          prompt: prompt,
          options: options,
          provider_runtime: runtime
        )
      else
        Runners::HarnessExecutionPlan.for_runner_key(
          runner_key: RunnerSupport.runner_key_for_agent_type(runner_key),
          prompt: prompt,
          options: options,
          provider_runtime: runtime
        )
      end

      plan = disable_codex_apps(plan) if disable_codex_apps_for_review_goal?(runner_key, agent_run)

      @harness_plan_cache[cache_key] = plan
    end

    def disable_codex_apps_for_review_goal?(runner_key, agent_run)
      return false unless agent_run&.review_goal?

      RunnerSupport.runner_key_for_agent_type(runner_key) == "codex"
    rescue ArgumentError
      false
    end

    def disable_codex_apps(plan)
      return plan if plan.command.include?("--disable") && plan.command.each_cons(2).any? { |left, right| left == "--disable" && right == "apps" }

      command = plan.command.dup
      disable_index = command.index("exec") || 0
      command.insert(disable_index + 1, "--disable", "apps")

      Runners::HarnessExecutionPlan::Result.new(
        command: command,
        env: plan.env,
        preparation: plan.preparation,
        stdin_data: plan.stdin_data
      )
    end

    def command_env_for(command_context, prompt)
      env = marketplace_runtime_env(command_context.runner).dup
      runner_entry = runner_entry_for(command_context.runner_candidate, command_context.user)
      return env.merge(direct_outbound_execution_plan(runner_entry, prompt).env) if runner_entry&.agent_harness_runtime?
      return env unless runner_entry

      env.merge!(runner_entry.direct_outbound_exec_env) if runner_entry.requires_direct_outbound?
      env.merge!(api_key_command_env(runner_entry)) if runner_entry.api_key?
      env
    end

    # @spec RUNNER-FALLBACK-002
    def command_preparation_for(command_context, prompt, agent_run: nil)
      runner_entry = runner_entry_for(command_context.runner_candidate, command_context.user)
      return direct_outbound_execution_plan(runner_entry, prompt, agent_run: agent_run).preparation if runner_entry&.agent_harness_runtime?
      return nil unless runner_entry || harness_execution_plan_supported?(command_context.runner)

      if runner_entry&.requires_direct_outbound?
        return harness_execution_plan_for(
          command_context.runner,
          prompt,
          runner_entry: runner_entry,
          user: command_context.user,
          agent_run: agent_run
        ).preparation
      end

      harness_execution_plan_for(
        command_context.runner,
        prompt,
        runner_entry: runner_entry,
        user: command_context.user,
        agent_run: agent_run
      ).preparation
    end

    # @spec AGENT-HARNESS-006
    def command_stdin_options(command_context, prompt, agent_run: nil)
      runner_entry = runner_entry_for(command_context.runner_candidate, command_context.user)
      return {} unless runner_entry || harness_execution_plan_supported?(command_context.runner)

      plan = if runner_entry&.agent_harness_runtime?
        direct_outbound_execution_plan(runner_entry, prompt, agent_run: agent_run)
      else
        harness_execution_plan_for(command_context.runner, prompt, runner_entry: runner_entry,
          user: command_context.user, agent_run: agent_run)
      end
      plan.stdin_data.nil? ? {} : { stdin_data: plan.stdin_data }
    end

    def harness_execution_plan_supported?(runner_key)
      harness_provider_for(runner_key)
      true
    rescue AgentHarness::ConfigurationError, KeyError
      false
    end

    # Assembles the effective MCP server list from the agent run's
    # provisioned servers into the format expected by agent-harness
    # (array of Hashes with :name, :transport, :command/:url, etc.).
    #
    # Returns an empty array when no MCP servers are configured.
    def effective_mcp_servers_for(agent_run)
      provisioned = agent_run.mcp_provisioned_servers
      return [] if provisioned.blank?

      servers = []
      Array(provisioned["stdio_servers"]).each do |server|
        servers << server.symbolize_keys.slice(:name, :transport, :command, :args, :env)
      end
      Array(provisioned["url_servers"]).each do |server|
        servers << server.symbolize_keys.slice(:name, :transport, :url)
      end
      servers
    end

    # Validates that the runner supports MCP before attempting execution.
    # Raises RunnerExecutionError with a clear message when a run has MCP
    # servers but the selected runner does not support them, allowing the
    # fallback loop to try the next runner.
    def validate_runner_mcp_support!(runner_key, mcp_servers)
      return if mcp_servers.blank?

      harness_provider = begin
        harness_provider_for(runner_key)
      rescue AgentHarness::ConfigurationError, KeyError
        raise RunnerExecutionError,
          "Runner #{runner_key} is not recognized and cannot be validated for MCP support"
      end

      unless harness_provider.supports_mcp?
        raise RunnerExecutionError,
          "Runner #{runner_key} does not support MCP servers. " \
          "Select a runner with MCP capability or remove MCP servers from this project."
      end
    end

    # Combines two ExecutionPreparation instances by concatenating their
    # file_writes. Returns whichever is non-nil when only one is present.
    def merge_preparations(base, additional)
      return additional if base.nil?
      return base if additional.nil?

      AgentHarness::ExecutionPreparation.new(
        file_writes: base.file_writes + additional.file_writes
      )
    end

    # Builds an execution plan for runners that use the agent-harness
    # runtime directly (e.g. opencode, copilot). MCP servers are
    # intentionally NOT propagated here because none of the runners
    # that route through this path currently support MCP — see
    # validate_runner_mcp_support! which rejects them earlier. If a
    # runner gains MCP support in the future, this method (and its
    # cache key) must be updated to include @effective_mcp_servers,
    # mirroring harness_execution_plan_for.
    def direct_outbound_execution_plan(runner_entry, prompt, agent_run: nil)
      @direct_outbound_execution_plan_cache ||= {}
      runtime = selected_runner_runtime(runner_entry, nil, agent_run)
      cache_key = [ runner_entry.id, prompt, runtime_cache_key(runtime) ]
      return @direct_outbound_execution_plan_cache[cache_key] if @direct_outbound_execution_plan_cache.key?(cache_key)

      @direct_outbound_execution_plan_cache[cache_key] = Runners::HarnessExecutionPlan.call(
        runner: runner_entry,
        prompt: prompt,
        options: { dangerous_mode: true },
        provider_runtime: runtime
      )
    end

    def runner_command_key(runner_candidate, agent_run, user = nil)
      runner_entry = runner_entry_for(runner_candidate, user)
      return runner_candidate unless runner_entry
      return "claude_code" if agent_run&.runner_id == runner_entry.id && runner_entry.runner_key == "claude" && agent_run.agent_type == "claude_code"

      runner_entry.runner_key
    end

    def state_key_for(runner_candidate, runner, user = nil)
      runner_entry = runner_entry_for(runner_candidate, user)
      return runner_entry.routing_key if runner_entry&.api_key?
      return runner_entry.runner_key if runner_entry

      canonical_runner(runner)
    end

    def runner_entry_for(runner_candidate, user)
      return runner_candidate if runner_candidate.is_a?(Runner)
      return nil unless user
      return nil unless Runner.routing_key?(runner_candidate)

      @runner_entry_cache ||= {}
      cache_key = [ user.id, runner_candidate ]
      return @runner_entry_cache[cache_key] if @runner_entry_cache.key?(cache_key)

      @runner_entry_cache[cache_key] = Runner.for_identifier(user, runner_candidate)
    end
    alias_method :provider_entry_for, :runner_entry_for

    def deduplicate_runner_candidates(primary_runner:, fallback_runners:, user:)
      runners = [ primary_runner ]
      seen = Set.new([ canonical_runner_candidate(primary_runner, user) ])

      Array(fallback_runners).each do |runner_candidate|
        canonical_candidate = canonical_runner_candidate(runner_candidate, user)
        next if seen.include?(canonical_candidate)

        seen << canonical_candidate
        runners << runner_candidate
      end

      runners.select do |runner_candidate|
        self.class.container_executable?(runner_command_key(runner_candidate, nil, user))
      end
    end

    def canonical_runner_candidate(runner_candidate, user)
      runner_entry = runner_entry_for(runner_candidate, user)
      return runner_entry.runner_key if runner_entry

      canonical_runner(runner_candidate)
    end

    def load_rate_limit_fallbacks(user)
      return {} unless user
      return {} if user.new_record?

      executable_keys = RunnerSupport.container_executable_runner_keys

      # @spec RUNNER-USAGE-003 — rate-limit fallback roles cannot bypass the
      # agent-run usage permission.
      # @spec DIRECT-OUTBOUND-CATALOG-014 — retired-provider runners are excluded.
      user.runners.without_retired_providers.api_key.rate_limit_fallback.for_agent_runs.for_fallback
        .where(runner_key: executable_keys)
        .ordered
        .group_by(&:runner_key)
        .transform_values { |entries| entries.map(&:routing_key) }
    end

    def insert_rate_limit_fallbacks!(runners:, index:, runner_candidate:, runner:, agent_run:)
      fallback_candidates = rate_limit_fallback_candidates_for(runner_candidate, runner, runners)
      return if fallback_candidates.empty?

      logger.info(
        message: "agent_execution.rate_limit_fallback_available",
        runner: canonical_runner(runner),
        agent_run_id: agent_run.id,
        fallback_runners: fallback_candidates
      )

      runners.insert(index + 1, *fallback_candidates)
    end

    def rate_limit_fallback_candidates_for(runner_candidate, runner, runners)
      candidates = peek_rate_limit_fallback_candidates(runner_candidate, runner, runners)
      @inserted_rate_limit_fallbacks.merge(candidates)
      candidates
    end

    # Returns eligible rate-limit fallback candidates without marking them as
    # inserted. Use this when you need to check whether fallbacks exist (e.g.,
    # for container recovery decisions) without consuming them.
    def peek_rate_limit_fallback_candidates(runner_candidate, runner, runners)
      @inserted_rate_limit_fallbacks ||= Set.new

      canonical_key = canonical_runner(runner)
      configured = Array(@rate_limit_fallbacks&.fetch(canonical_key, []))
      return [] if configured.empty?

      already_scheduled = runners.to_set
      current_runner = runner_candidate.to_s

      configured.reject do |candidate|
        candidate == current_runner ||
          @inserted_rate_limit_fallbacks.include?(candidate) ||
          already_scheduled.include?(candidate)
      end
    end

    def simulated_runner_attempt_count(agent_run, runners, user)
      @rate_limit_fallbacks = load_rate_limit_fallbacks(user)
      @inserted_rate_limit_fallbacks = Set.new
      simulated_runners = runners.dup

      index = 0
      while index < simulated_runners.length
        runner_candidate = simulated_runners[index]
        runner = runner_command_key(runner_candidate, agent_run, user)
        fallback_candidates = rate_limit_fallback_candidates_for(runner_candidate, runner, simulated_runners)
        simulated_runners.insert(index + 1, *fallback_candidates) if fallback_candidates.any?
        index += 1
      end

      simulated_runners.size
    end

    # Returns a per-entry identifier suitable for persisting in
    # runners_attempted and final_runner. Uses the routing key for
    # API-key-backed entries so that multiple entries sharing the same
    # runner_key remain distinguishable; uses runner_key for
    # subscription entries so the value stays compatible with
    # matches_identifier?, effective_runner_sql, and dashboard
    # aggregations (which group by runner key, not agent_type).
    def runner_attempt_label(runner_candidate, agent_run, user)
      runner_entry = runner_entry_for(runner_candidate, user)
      return runner_entry.routing_key if runner_entry&.api_key?
      return runner_entry.runner_key if runner_entry
      runner_command_key(runner_candidate, agent_run, user)
    end

    def runner_attempt_labels(runners, agent_run, user)
      runners.map do |runner_candidate|
        runner_entry = runner_entry_for(runner_candidate, user)
        if runner_entry&.display_name
          runner_entry.display_name
        elsif Runner.routing_key?(runner_candidate)
          "Deleted runner entry"
        else
          runner_command_key(runner_candidate, agent_run, user)
        end
      end
    end

    class << self
      def runner_attempt_count_for_run(agent_run:, user_settings:)
        return 1 unless user_settings

        activity = new
        runners = activity.send(:build_runner_order, agent_run, user_settings)
        count = activity.send(:simulated_runner_attempt_count, agent_run, runners, user_settings.user)

        [ count, 1 ].max
      end
    end

    # Wraps a runner command so that, when subscription auth is active,
    # proxy-related env vars are unset and the CLI talks directly to the
    # runner. The prompt is passed as a positional parameter ($1) to
    # preserve multi-line content from augment_prompt_for_goal. The
    # unset-var list is shared with Runners::TestAgent via
    # RunnerSupport.subscription_auth_unset_vars_for.
    def subscription_auth_command(runner, command_prefix, prompt)
      base = command_prefix.shelljoin
      env_flag = "PAID_#{runner.upcase}_SUBSCRIPTION_AUTH"
      unset_flags = subscription_auth_unset_vars_for(runner)
      unset_str = unset_flags.map { |var| "-u #{var}" }.join(" ")

      script = "if [ \"$#{env_flag}\" = \"1\" ]; then env #{unset_str} #{base} \"$1\"; " \
        "else printf '%s\\n' '#{CLAUDE_MISSING_AUTH}' >&2; exit 78; fi"
      [ "sh", "-c", script, "--", prompt ]
    end

    def api_key_auth_command(runner_entry, command_prefix, prompt)
      base = command_prefix.shelljoin
      env_assignments = api_key_env_var_names_for(runner_entry)
        .map { |var| %(#{var}="paid-run:$AGENT_RUN_ID:$PROXY_TOKEN") }
        .join(" ")
      header_assignments = api_key_proxy_header_assignments_for(runner_entry)
        .join(" ")
      unset_str = api_key_attempt_unset_vars_for(runner_entry).map { |var| "-u #{var}" }.join(" ")

      script = "env #{unset_str} #{header_assignments} #{env_assignments} #{base} \"$1\""
      [ "sh", "-c", script, "--", prompt ]
    end

    # An API-key attempt must not inherit the subscription login the container
    # may also carry for a fallback runner. Claude prefers
    # CLAUDE_CODE_OAUTH_TOKEN over ANTHROPIC_API_KEY, so the subscription
    # token is removed for the API-key attempt.
    def api_key_attempt_unset_vars_for(runner_entry)
      return [] unless runner_entry.runner_key == "claude"

      [ "CLAUDE_CODE_OAUTH_TOKEN" ]
    end

    def api_key_command_env(runner_entry)
      { "PAID_PROVIDER_ID" => runner_entry.id.to_s }
    end

    def api_key_env_var_names_for(runner_entry)
      harness_provider_for(runner_entry.runner_key).api_key_env_var_names
    end

    def api_key_proxy_header_assignments_for(runner_entry)
      case runner_entry.runner_key
      when "gemini"
        [
          %(GOOGLE_HEADER_X_PAID_PROVIDER_ID="$PAID_PROVIDER_ID"),
          %(GEMINI_CLI_CUSTOM_HEADERS="X-Agent-Run-Id: $AGENT_RUN_ID, X-Proxy-Token: $PROXY_TOKEN, X-Paid-Provider-Id: $PAID_PROVIDER_ID")
        ]
      when "codex"
        [ %(OPENAI_HEADER_X_PAID_PROVIDER_ID="$PAID_PROVIDER_ID") ]
      when "claude", "cursor"
        [
          %(ANTHROPIC_BASE_URL="$PAID_PROXY_URL/api/proxy/anthropic"),
          %(ANTHROPIC_HEADER_X_AGENT_RUN_ID="$AGENT_RUN_ID"),
          %(ANTHROPIC_HEADER_X_PROXY_TOKEN="$PROXY_TOKEN"),
          %(ANTHROPIC_HEADER_X_PAID_PROVIDER_ID="$PAID_PROVIDER_ID")
        ]
      else
        []
      end
    end

    def subscription_auth_unset_vars_for(runner)
      RunnerSupport.subscription_auth_unset_vars_for(runner)
    end

    # Wraps the harness execution plan command with `env -u` to strip
    # proxy-specific headers inherited from container startup so they
    # are not forwarded to the real runner API.
    def harness_runtime_command(runner_entry, prompt, agent_run: nil)
      plan = direct_outbound_execution_plan(runner_entry, prompt, agent_run: agent_run)
      unset_vars = RunnerSupport.harness_runtime_unset_vars_for(runner_entry.runner_key)
      RunnerSupport.command_with_unset_env(plan.command, unset_vars)
    end

    def capture_head_sha(execution_environment, agent_run)
      git_ops = Containers::GitOperations.new(
        container_service: execution_environment,
        agent_run: agent_run
      )
      sha = git_ops.head_sha
      persist_pre_run_head_sha(agent_run, sha)
      sha
    rescue => e
      logger.warn(
        message: "agent_execution.capture_head_sha_failed",
        agent_run_id: agent_run.id,
        error: e.message
      )
      nil
    end

    # Commits any uncommitted changes the agent left behind.
    # Agents may edit files without running git add/commit;
    # this ensures those edits are captured before push.
    def commit_uncommitted_changes(agent_run)
      return unless agent_run.container_id.present?

      committed = with_change_detection_retry(agent_run, operation: "commit_uncommitted_changes") do
        execution_environment = reconnect_container(agent_run)
        git_ops = Containers::GitOperations.new(
          container_service: execution_environment,
          agent_run: agent_run
        )

        git_ops.commit_uncommitted_changes
      end

      agent_run.log!("system", "Auto-committed uncommitted agent changes") if committed
    end

    def record_verification_result(agent_run, fallback_result:, record_missing: true, execution_environment: nil)
      return unless agent_run.create_pr_goal?
      # No verification_enabled? guard here: a binding Apple gate decision
      # must reach the recorder even when interactive verification is off;
      # the recorder itself skips projects with neither signal to record.
      # @spec APPLE-ATTEMPT-011
      return if agent_run.worktree_path.blank?

      AgentRuns::VerificationResultRecorder.call(
        agent_run: agent_run,
        repo_path: agent_run.worktree_path,
        fallback_result:,
        record_missing:,
        execution_environment:
      )
    end

    def record_verification_result_from_failed_attempt(agent_run)
      record_verification_result(agent_run, fallback_result: nil, record_missing: false)
    rescue => e
      logger.warn(
        message: "agent_execution.verification_result_record_failed",
        agent_run_id: agent_run.id,
        error: e.message
      )
    end

    def persist_pre_run_head_sha(agent_run, sha)
      return if sha.blank?
      return unless agent_run.create_pr_goal? || agent_run.existing_pr?

      metadata = agent_run.external_metadata.deep_dup
      return if metadata["pre_run_head_sha"].present?

      agent_run.update!(external_metadata: metadata.merge("pre_run_head_sha" => sha))
    end

    # Evaluates pre-commit requirements for the agent run.
    # Returns a hash with :passed, :results, and :blocking keys.
    def evaluate_pre_commit_requirements(agent_run)
      return { passed: true, results: [], blocking: false } if PreCommitRequirements::Evaluate.requirements_for(agent_run).empty?

      execution_environment = with_change_detection_retry(agent_run, operation: "dependency_lockfile_inspection") do
        reconnect_container(agent_run)
      end
      git_ops = Containers::GitOperations.new(container_service: execution_environment, agent_run: agent_run)
      git_ops.with_preserved_dependency_locks do
        PreCommitRequirements::Evaluate.call(agent_run: agent_run)
      end
    rescue Temporalio::Error::CanceledError
      raise
    rescue Containers::GitOperations::Error => e
      raise Temporalio::Error::ApplicationError.new(
        "Post-run dependency lockfile validation failed: #{e.message}",
        type: POST_RUN_BOOKKEEPING_ERROR_TYPE,
        non_retryable: true
      )
    rescue => e
      raise if e.is_a?(Temporalio::Error::ApplicationError) && e.type == POST_RUN_BOOKKEEPING_ERROR_TYPE

      logger.warn(
        message: "agent_execution.pre_commit_evaluation_failed",
        agent_run_id: agent_run.id,
        error: e.message
      )
      # Fail closed: treat evaluation crashes as blocking so configured
      # enforcement is never silently bypassed.
      {
        passed: false,
        results: [ { type: "error", message: "Pre-commit evaluation failed: #{e.message}" } ],
        blocking: true
      }
    end

    # @spec NO-OUTPUT-ISSUE-014
    def check_for_changes(agent_run, pre_agent_sha)
      return false unless agent_run.container_id.present?

      if agent_run.create_pr_goal? && !agent_run.existing_pr?
        pre_agent_sha = agent_run.base_commit_sha.presence || agent_run.external_metadata["pre_run_head_sha"].presence || pre_agent_sha
      end

      with_change_detection_retry(agent_run, operation: "check_for_changes") do
        execution_environment = reconnect_container(agent_run)

        git_ops = Containers::GitOperations.new(
          container_service: execution_environment,
          agent_run: agent_run
        )

        if pre_agent_sha.present?
          git_ops.has_changes_since?(pre_agent_sha)
        else
          git_ops.has_changes?
        end
      end
    end

    def with_change_detection_retry(agent_run, operation:)
      attempt = 0

      begin
        attempt += 1
        yield(attempt)
      rescue Temporalio::Error::CanceledError
        raise
      rescue StandardError => e
        transient = transient_container_error?(e)

        if transient && attempt < CHANGE_DETECTION_MAX_ATTEMPTS
          logger.warn(
            message: "agent_execution.change_detection_retry",
            agent_run_id: agent_run.id,
            operation: operation,
            attempt: attempt,
            max_attempts: CHANGE_DETECTION_MAX_ATTEMPTS,
            error_class: e.class.name,
            error: e.message
          )
          sleep(CHANGE_DETECTION_RETRY_BACKOFF * attempt)
          retry
        end

        logger.error(
          message: "agent_execution.change_detection_failed",
          agent_run_id: agent_run.id,
          operation: operation,
          attempt: attempt,
          max_attempts: CHANGE_DETECTION_MAX_ATTEMPTS,
          transient: transient,
          error_class: e.class.name,
          error: e.message
        )
        raise Temporalio::Error::ApplicationError.new(
          "Post-run #{operation} failed after #{attempt} attempts: #{e.class}: #{e.message}",
          type: POST_RUN_BOOKKEEPING_ERROR_TYPE,
          non_retryable: true
        )
      end
    end
    alias_method :validate_provider_mcp_support!, :validate_runner_mcp_support!

    def transient_container_error?(error)
      return true if error_or_cause_matches?(error, Containers::Provision::ExecutionError)
      return true if reconnect_failure?(error)

      current = error

      while current
        return true if [
          Docker::Error::DockerError,
          Timeout::Error,
          EOFError,
          Errno::ECONNREFUSED,
          Errno::EHOSTUNREACH,
          Errno::ECONNRESET,
          Errno::EPIPE,
          Errno::ETIMEDOUT,
          SocketError
        ].any? { |klass| current.is_a?(klass) }
        return true if current.class.ancestors.any? { |ancestor| ancestor.name == "Excon::Error" }
        return true if %w[Net::OpenTimeout Net::ReadTimeout].include?(current.class.name)

        break unless current.respond_to?(:cause)
        current = current.cause
      end

      false
    end

    def reconnect_failure?(error)
      error_or_cause_matches?(error, Containers::Provision::ProvisionError) do |candidate|
        candidate.message.start_with?("Failed to reconnect to container:")
      end
    end

    # Filters candidates down to those the main runner loop would actually
    # attempt, mirroring its skip checks (deleted entry, disabled for agent
    # runs, rate limited/circuit open, or failed model resolution). Recovering
    # a container ahead of a candidate the loop would skip anyway wastes a
    # reprovision.
    # @spec RUNNER-FALLBACK-014
    def eligible_fallback_candidates(fallback_remaining, agent_run:, user_settings:, runner_states:)
      Array(fallback_remaining).select do |runner_candidate|
        fallback_candidate_eligible?(runner_candidate, agent_run: agent_run, user_settings: user_settings, runner_states: runner_states)
      end
    end

    def fallback_candidate_eligible?(runner_candidate, agent_run:, user_settings:, runner_states:)
      runner_entry = runner_entry_for(runner_candidate, user_settings.user)
      return false if Runner.routing_key?(runner_candidate) && runner_entry.nil?
      return false if runner_entry && !runner_entry.enabled_for_agent_runs?
      resolved_model = resolve_tier_model_for(runner_candidate, agent_run, user_settings.user)
      if resolved_model&.failure? &&
          (agent_run.explicit_model_request? || !direct_outbound_runner?(runner_candidate, user_settings.user))
        return false
      end

      runner = runner_command_key(runner_candidate, nil, user_settings.user)
      runner_state_name = state_key_for(runner_candidate, runner, user_settings.user)
      !runner_unavailable?(user_settings, runner_state_name, runner_states)
    end

    def recover_container_for_fallback!(agent_run:, runner:, error_type:, error_message:, fallback_remaining:)
      # Re-cloning would overwrite the uninspected workspace we just preserved.
      if agent_run.reload.failed_workspace_retained?
        logger.warn(message: "agent_execution.fallback_requires_workspace_recovery", agent_run_id: agent_run.id)
        return false
      end

      if Array(fallback_remaining).blank?
        logger.error(
          message: "agent_execution.container_unavailable_breaking_runner_loop",
          agent_run_id: agent_run.id,
          container_id: agent_run.container_id,
          error: error_message,
          error_type: error_type,
          reason: "no_fallback_remaining"
        )
        return false
      end

      reprovision_container_for_fallback!(agent_run)
      logger.info(
        message: "agent_execution.container_reprovisioned_for_fallback",
        agent_run_id: agent_run.id,
        runner: runner,
        next_runners: Array(fallback_remaining).take(3)
      )
      true
    rescue StandardError => e
      logger.error(
        message: "agent_execution.container_unavailable_breaking_runner_loop",
        agent_run_id: agent_run.id,
        container_id: agent_run.container_id,
        error: error_message,
        error_type: error_type,
        reprovision_error: e.message
      )
      false
    end

    def container_unavailable_for_fallback?(agent_run)
      agent_run.reload
      return true if agent_run.container_id.blank?

      execution_environment = reconnect_container(agent_run)

      !execution_environment.container_running?
    rescue StandardError => e
      return true if e.is_a?(ActiveRecord::RecordNotFound)
      return true if e.is_a?(Temporalio::Error::ApplicationError) && e.type == "ContainerNotProvisioned"
      return true if error_or_cause_matches?(e, Containers::Provision::ProvisionError) { |candidate|
        candidate.message.match?(/\AContainer .* not found\z/)
      }
      return false if reconnect_failure?(e)

      false
    end

    def reprovision_container_for_fallback!(agent_run)
      agent_run.ensure_proxy_token!
      agent_run.provision_execution_environment(restart_provisioning_cycle: true)
      return unless agent_run.repo_cloned?

      execution_environment = reconnect_container(agent_run)
      git_ops = Containers::GitOperations.new(container_service: execution_environment, agent_run: agent_run)
      restore_repo_for_fallback!(git_ops, agent_run)
      git_ops.install_artifact_excludes
      install_quality_hooks_for_fallback(git_ops, agent_run)
      git_ops.install_co_author_hook
    end

    def restore_repo_for_fallback!(git_ops, agent_run)
      branch_name = agent_run.branch_name
      raise RunnerExecutionError, "Cannot restore repo without branch name" if branch_name.blank?

      git_ops.clone_and_restore_branch(
        branch_name: branch_name,
        base_commit_sha: agent_run.base_commit_sha,
        pull_request_number: agent_run.source_pull_request_number
      )
    end

    def install_quality_hooks_for_fallback(git_ops, agent_run)
      # Delegate to the shared concern method to avoid duplication
      install_quality_hooks(git_ops, agent_run)
    end

    def timeout_attempt_diagnostics(timeout_error:, timeout_type:, heartbeat:, effective_timeout:, startup_timeout:, effective_idle_timeout:)
      runner_idle_timeout = heartbeat&.idle_timeout_for(effective_idle_timeout)
      diagnostics = timeout_error.diagnostics.dup
      diagnostics["output_received"] = timeout_type != "startup" if !diagnostics.key?("output_received") && timeout_type.present?

      diagnostics.merge(
        "timeout_type" => timeout_type,
        "effective_timeout_seconds" => effective_timeout,
        "startup_timeout_seconds" => startup_timeout,
        "configured_idle_timeout_seconds" => effective_idle_timeout,
        "idle_timeout_seconds" => runner_idle_timeout || effective_idle_timeout,
        "heartbeat_supported" => heartbeat&.available? || false,
        "heartbeat_path_configured" => heartbeat&.heartbeat_path.present? || false
      ).compact
    end

    def claude_silent_startup_heartbeat_failure?(runner:, timeout_type:, diagnostics:)
      return false unless RunnerSupport.runner_key_for_agent_type(runner).to_s == "claude"
      return false unless timeout_type == "startup"

      timeout_data = diagnostics.to_h.stringify_keys.slice(*CLAUDE_SILENT_STARTUP_HEARTBEAT_KEYS)
      timeout_data["output_received"] == false &&
        timeout_data["stdout_bytes"].to_i.zero? &&
        timeout_data["stderr_bytes"].to_i.zero? &&
        timeout_data["heartbeat_supported"] == true &&
        timeout_data["heartbeat_path_configured"] == true &&
        timeout_data["heartbeat_active"].nil? &&
        timeout_data["heartbeat_age_seconds"].nil?
    end

    def claude_silent_startup_heartbeat_failure_message(timeout_type:, diagnostics:)
      detail = diagnostics.to_h.stringify_keys.slice(*CLAUDE_SILENT_STARTUP_HEARTBEAT_KEYS)
      "Claude #{timeout_type}_timeout reclassified as execution failure: " \
        "silent startup with configured heartbeat produced no output and no readable heartbeat. " \
        "This usually indicates the known Claude heartbeat/MCP startup bug rather than a normal provider timeout. " \
        "diagnostics=#{detail.to_json}"
    end

    def error_or_cause_matches?(error, klass, &)
      current = error

      while current
        return true if current.is_a?(klass) && (!block_given? || yield(current))

        break unless current.respond_to?(:cause)
        current = current.cause
      end

      false
    end

    # @spec PROMPT-ASSEMBLY-008, PROMPT-ASSEMBLY-009, PROMPT-ASSEMBLY-016
    def augment_prompt_for_goal(agent_run, prompt)
      goal_text, verification_text, verification_fallback = goal_prompt_inputs(agent_run, prompt)
      prompt_builder = prompt_builder_for(agent_run)
      return legacy_augmented_prompt(agent_run, prompt, goal_text, verification_text, verification_fallback) unless prompt_builder == Prompts::BuildForPr::PROMPT_ASSEMBLY_BUILDER

      result = PromptAssembly::GoalAssembly.call(
        agent_run: agent_run,
        base_prompt: prompt,
        goal_text: goal_text,
        verification_text: verification_text
      )
      record_prompt_assembly(agent_run, result)
      record_prompt_builder(agent_run, prompt_builder)
      [ result.text, verification_fallback ]
    end

    # Returns [goal_text, verification_text, verification_fallback]. For
    # create_issue/enhance_issue/review the goal wrapper embeds the base prompt
    # so the rendered wrapper is the full goal_text. For create_pr the
    # verification section is returned separately so the assembly can append it
    # as its own section. Other goals contribute no wrapper.
    def goal_prompt_inputs(agent_run, prompt)
      if agent_run.create_issue_goal?
        [ augment_prompt_for_issue_goal(agent_run, prompt), nil, nil ]
      elsif agent_run.enhance_issue_goal?
        [ augment_prompt_for_enhance_issue_goal(agent_run, prompt), nil, nil ]
      elsif agent_run.review_goal?
        [ augment_prompt_for_review_goal(agent_run, prompt), nil, nil ]
      elsif agent_run.create_pr_goal?
        verification_text, fallback = verification_section_for(agent_run)
        [ nil, verification_text, fallback ]
      else
        [ nil, nil, nil ]
      end
    end

    # Returns [verification_content, fallback_result]. The verification section
    # content is contributed to the assembly rather than concatenated here, so
    # it is recorded as its own provenance section.
    def verification_section_for(agent_run)
      section = AgentRuns::VerificationPrompt.call(
        agent_run: agent_run,
        repo_path: agent_run.worktree_path
      )

      [ section.content, section.fallback_result ]
    end

    def legacy_augmented_prompt(agent_run, prompt, goal_text, verification_text, verification_fallback)
      record_prompt_builder(agent_run, Prompts::BuildForPr::LEGACY_PROMPT_BUILDER)
      return [ goal_text, verification_fallback ] if goal_text.present?
      return [ prompt, verification_fallback ] if verification_text.blank?

      [ [ prompt, verification_text ].join("\n\n"), verification_fallback ]
    end

    def prompt_builder_for(agent_run)
      return agent_run.prompt_builder if agent_run.prompt_builder.present?

      if FeatureFlags.enabled?(:prompt_assembly, project: agent_run.project)
        Prompts::BuildForPr::PROMPT_ASSEMBLY_BUILDER
      else
        Prompts::BuildForPr::LEGACY_PROMPT_BUILDER
      end
    end

    def record_prompt_assembly(agent_run, result)
      agent_run.record_prompt_assembly!(result.provenance)
    rescue => e
      logger.warn(
        message: "agent_execution.prompt_assembly_record_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message
      )
    end

    def record_prompt_builder(agent_run, builder)
      agent_run.record_prompt_builder!(builder)
    rescue => e
      logger.warn(
        message: "agent_execution.prompt_builder_record_failed",
        agent_run_id: agent_run.id,
        prompt_builder: builder,
        error_class: e.class.name,
        error: e.message
      )
    end

    # Goal-augmentation prompts.
    #
    # The active templates live in db/seeds/prompts.rb under the slugs
    # `goal.create_github_issue` and `goal.review_pull_request`. The
    # FALLBACK_* constants below are the safety net used when the seeded
    # row is missing or deactivated; they must stay in sync with the seeds.
    # spec/db/prompt_seeds_spec.rb asserts both pairs match.
    ISSUE_GOAL_PROMPT_SLUG = Prompts::GoalCreateGithubIssue::PROMPT_SLUG

    FALLBACK_ISSUE_GOAL_PROMPT = Prompts::GoalCreateGithubIssue::TEMPLATE

    NO_DECOMPOSE_LABEL = "no-decompose"

    DECOMPOSITION_INSTRUCTIONS = <<~'INSTRUCTIONS'
      ## Feature Decomposition

      The feature request you are analyzing is large enough to benefit from decomposition
      into multiple smaller, focused issues. Instead of creating a single large issue
      through the GitHub proxy, output a structured decomposition plan as a JSON array
      wrapped in HTML comment markers.

      The decomposition plan should break the feature into small, focused sub-issues that
      each produce a single PR. Order them so foundational work (data model, migrations)
      comes before dependent work (services, controllers, views).

      Each sub-issue must declare its dependencies using zero-based indices into the plan array.

      Output format:

      <!-- multi-issue-plan-start -->
      [
        {"title": "Add data model for feature X", "body": "Create migrations and models...", "dependencies": []},
        {"title": "Implement service layer for X", "body": "Build service objects...", "dependencies": [0]},
        {"title": "Add API endpoints for X", "body": "Create controller actions...", "dependencies": [1]},
        {"title": "Build UI views for X", "body": "Add view components...", "dependencies": [2]}
      ]
      <!-- multi-issue-plan-end -->

      If you are decomposing the work, do NOT create any GitHub issue directly.
      The platform will create the issues from the plan and automatically update the
      current source issue as the parent tracking issue with a task list of all
      created sub-issues.

      If a different existing issue should be the parent tracker instead, include:

      <!-- parent-issue: EXISTING_ISSUE_NUMBER -->

      before the plan. Otherwise the source issue is used. Each task's `dependencies`
      array contains indices of tasks that must be completed first.

      Rules:
      - Each sub-issue should be scoped to a single focused PR
      - Dependencies must form a valid DAG (no cycles)
      - Include clear acceptance criteria in each sub-issue body
      - Maximum 20 sub-issues
      - Use the numeric `dependencies` array for dependency wiring; do not put unresolved issue-number declarations inside task bodies.
      - Add optional `dependency_milestones`, an object keyed by dependency index, to choose `implementation` or `acceptance` for each prerequisite. Use implementation for a consumed merged contract and acceptance for a required accepted design/evaluation outcome; require acceptance of a specifically scoped adoption/qualification issue when an operating capability is needed. Omitted entries conservatively mean acceptance. Paid renders these as list items inside `paid:dependencies:start` / `paid:dependencies:end` HTML-comment bounds. Keep discovery history and related work outside dependency declarations.
    INSTRUCTIONS

    # @spec REVIEW-PR-001, REVIEW-PR-004
    REVIEW_GOAL_PROMPT_SLUG = Prompts::GoalReviewPullRequest::PROMPT_SLUG

    # Code fallback for the review-PR goal when the seeded row is missing or
    # deactivated. Bound to the shared source in
    # Prompts::GoalReviewPullRequest::TEMPLATE so the seed and the fallback
    # cannot drift. The "Generated no new comments." phrase in the template
    # is matched (case-insensitive) by
    #   ScanPaidPrsActivity::REVIEW_BOT_CLEAN_PATTERN = /generated no (?:new )?comments/i
    # which is how Paid recognizes a clean review and stops the review loop.
    # spec/db/prompt_seeds_spec.rb has a coupling spec — if you change the
    # matcher pattern, update the shared source together or the spec will
    # fail.
    # @spec REVIEW-PR-002, REVIEW-PR-003, REVIEW-PR-005, REVIEW-PR-006
    FALLBACK_REVIEW_GOAL_PROMPT = Prompts::GoalReviewPullRequest::TEMPLATE

    ENHANCE_ISSUE_GOAL_PROMPT_SLUG = "goal.enhance_issue"

    # @spec ISSUE-ENHANCEMENT-001
    # @spec ISSUE-ENHANCEMENT-008
    # @spec ISSUE-ENHANCEMENT-009
    # @spec ISSUE-ENHANCEMENT-014 @spec ISSUE-ENHANCEMENT-020
    # @spec ISSUE-ENHANCEMENT-018
    FALLBACK_ENHANCE_ISSUE_GOAL_PROMPT = <<~'AUGMENTED'
      {{base_prompt}}

      ---
      IMPORTANT: Your goal is to ENHANCE AN EXISTING ISSUE by adding context or asking clarifying questions.
      Do NOT write code, create PRs, create new issues, push commits, or post GitHub comments.

      This run is read-only: do NOT modify files in /workspace, commit, push, create a PR,
      or mutate GitHub. The workflow discards workspace modifications and posts the validated
      enhancement comment itself. You can explore and read the repo freely.
      State directories (under /home/agent/) are writable for scratch/tooling needs.

      Read issue #{{issue_number}} in {{repo}}. Trusted collaborator comments are already included in
      the base prompt. Do not fetch raw issue comments. Explore the repository
      to self-answer codebase-determinable questions (existing models, platform targets, patterns, etc.)
      before asking the human. Only ask about genuine product, scope, or intent ambiguities.

      Write the comment in simplified technical English. Use short sentences. One idea per sentence.
      Use plain technical words. Do not stack jargon. Avoid nested clauses and long noun chains.
      Keep technical precision. Simplify the wording, not the meaning.

      You can search the project's knowledge base to look up existing code,
      symbols, routes, and patterns before asking questions:

      ```bash
      curl -s --connect-timeout 10 --max-time 30 "$KNOWLEDGE_SEARCH_URL?q=sortable+column+dashboard" \
        -H "X-Agent-Run-Id: $AGENT_RUN_ID" \
        -H "X-Proxy-Token: $PROXY_TOKEN"
      ```

      Use the GitHub API proxy only to read issue details:

      ```bash
      curl -s --connect-timeout 10 --max-time 30 "$GITHUB_API_URL/repos/{{repo}}/issues/{{issue_number}}" \
        -H "X-Agent-Run-Id: $AGENT_RUN_ID" \
        -H "X-Proxy-Token: $PROXY_TOKEN"
      ```

      When you are finished, print your result on stdout wrapped between
      delimiter lines (exactly `paid-enhance-issue-output` on its own line,
      before and after the JSON). Print nothing else between the markers:

      paid-enhance-issue-output
      {
        "sufficient_context": true or false,
        "comment_body": "Markdown comment with implementation context or concise numbered questions",
        "repair_target": "Concrete, assessable repair criterion when the issue contains a pending repair acceptance target",
        "questions": [
          {
            "question": "One short standalone question?",
            "choices": [
              { "label": "Option A", "detail": "Short consequence" },
              { "label": "Option B", "detail": "Alternative consequence" }
            ],
            "choice_type": "single",
            "recommendation": "Option A",
            "rationale": "Why this is a recommendation",
            "examples": ["Concrete example"],
            "evidence_references": ["app/path.rb:12"]
          }
        ]
      }
      paid-enhance-issue-output

      If sufficient_context is true, the comment_body should include:
      ## Implementation context
      ### Relevant files and symbols
      - ...
      ### Architecture notes
      - ...
      ### Suggested approach
      - ...

      When the issue contains `## Repair acceptance target` followed by `Pending trusted incident analysis.`,
      include a non-empty `repair_target`. Ground it in the recorded incident and the owning
      codebase intent. It must be a concrete criterion that an acceptance audit can assess;
      do not claim that the incident has recovered. If the incident lacks enough context,
      make the target a specific clarification or technical investigation with an owner and
      a release condition. Do not add this field for ordinary issues.

      If sufficient_context is false, include a non-empty `questions` array and
      make comment_body include the same concise numbered question labels:
      ## Clarifying questions
      1. ...
      ## Current context
      - ...

      Each `question` must be concise and standalone. Keep background, reasons,
      examples, references, and roadmap context out of its label. Put those facts
      in `rationale`, `examples`, and `evidence_references` instead. Supply
      `choices` only for an enumerable set of at least two options; with fewer
      options the question is not a choice question. Supply `recommendation`
      only when `evidence_references` directly support it; otherwise omit it.
      A recommendation is an aid, never a confirmed product decision.
      For each choice question, set `choice_type` to `single` when exactly one
      answer applies or `multi` when several answers may apply. It MUST match
      the marker family used in the comment body. Each structured `choices`
      entry MUST repeat its comment marker's Label and description byte-for-byte.
      A structured choice label must not contain the `)` character. Keep the
      complete comment_body to no more than 50,000 characters so publication
      does not truncate any numbered question or choice marker.

      Choice questions. When — and only when — a question has a short, enumerable
      set of answers, put the answers in a sub-list under the numbered question
      using these exact marker lines:

      1. Which storage backend should the export use?
         - ( ) SQLite) local file, zero setup
         - ( ) Postgres) already used for app data
         - ( ) Flat JSON) easiest to diff

      Use `- ( ) Label) description` lines when exactly one answer applies. Use
      `- [ ] Label) description` lines when several answers may apply. The Label
      is a short answer name of up to a few words and must not contain the `)`
      character. The description is one short sentence. Provide at least two
      option lines; with fewer options the question is not a choice question —
      write it as prose. Never use these markers for context bullets or for
      examples anywhere else in the comment.
    AUGMENTED

    def augment_prompt_for_issue_goal(agent_run, prompt)
      # When custom_prompt is set (PromptVersion path), BuildForIssue is
      # bypassed and knowledge context is not yet present — inject it here
      # so configuration experiments can participate.  When BuildForIssue
      # built the prompt it already injected knowledge with agent_run.
      if agent_run.custom_prompt.present? && agent_run.issue
        prompt = inject_knowledge_into_prompt(prompt, agent_run.issue, agent_run.project, agent_run)
      end

      decomposition = decomposition_instructions_for(agent_run)

      vars = {
        base_prompt: prompt,
        repo: validated_repo_name(agent_run),
        decomposition_instructions: decomposition
      }

      rendered = resolve_and_persist_goal_prompt(
        agent_run: agent_run,
        slug: ISSUE_GOAL_PROMPT_SLUG,
        variables: vars,
        fallback_template: FALLBACK_ISSUE_GOAL_PROMPT
      )

      maybe_assign_ab_test_variant(agent_run, ISSUE_GOAL_PROMPT_SLUG, rendered, vars)
    end

    def decomposition_instructions_for(agent_run)
      issue = agent_run.issue
      return "" unless issue&.body.present?
      return "" if issue.has_label?(NO_DECOMPOSE_LABEL)

      scope_result = ScopeAnalysis::Analyze.call(text: issue.body)
      return "" unless scope_result.should_decompose?

      logger.info(
        message: "agent_execution.decomposition_instructions_injected",
        agent_run_id: agent_run.id,
        confidence: scope_result.confidence,
        sub_components: scope_result.sub_components
      )

      DECOMPOSITION_INSTRUCTIONS
    end

    def augment_prompt_for_review_goal(agent_run, prompt)
      pr_number = agent_run.source_pull_request_number
      raise Temporalio::Error::ApplicationError.new(
        "Review goal requires source_pull_request_number",
        type: "MissingPRNumber",
        non_retryable: true
      ) unless pr_number

      vars = {
        base_prompt: prompt,
        repo: validated_repo_name(agent_run),
        pr_number: pr_number.to_s
      }

      rendered = resolve_and_persist_goal_prompt(
        agent_run: agent_run,
        slug: REVIEW_GOAL_PROMPT_SLUG,
        variables: vars,
        fallback_template: FALLBACK_REVIEW_GOAL_PROMPT
      )

      # @spec REVIEW-DEPTH-007 — the depth scope is a runtime-must-have section,
      # so it is appended after A/B variant resolution: maybe_assign_ab_test_variant
      # re-renders the variant from vars and would silently discard a section
      # appended to the pre-variant render. append_prompt_section keeps this
      # idempotent if a variant template already renders the section itself.
      rendered = maybe_assign_ab_test_variant(agent_run, REVIEW_GOAL_PROMPT_SLUG, rendered, vars)
      rendered = append_review_depth_scope(agent_run, rendered)
      rendered = append_fixing_forward_scope(agent_run, rendered)
      rendered
    end

    # @spec FIXING-FORWARD-002 — the factory-wide fixing-forward guidance is
    # appended outside the rendered review template, so a custom template
    # cannot drop it. append_prompt_section keeps it idempotent when a
    # template already renders the guidance itself.
    def append_fixing_forward_scope(agent_run, rendered)
      append_prompt_section(rendered, PromptAssembly::Sections::FixingForward.guidance_for(agent_run))
    end

    # @spec REVIEW-DEPTH-007 — append the investigation-scope section for the
    # run's effective review_depth preset. Always-on comment and JSON /
    # payload rules remain in the base template; this method only varies the
    # named categories so a focused run still has to back every comment with
    # the same evidence a thorough run does, and a thorough run cannot
    # publish speculative findings.
    def append_review_depth_scope(agent_run, rendered)
      section = review_depth_scope_section(agent_run.review_depth_snapshot)
      append_prompt_section(rendered, section)
    end

    def review_depth_scope_section(depth)
      preset = AgentRun::REVIEW_DEPTHS.include?(depth) ? depth : Project::DEFAULT_REVIEW_DEPTH

      case preset
      when "focused"
        <<~SCOPE.strip
          # Review Depth: Focused

          Investigation scope is intentionally narrow for this rule. Look for
          actionable correctness and security findings only. Each finding
          must include a concrete failure scenario (input, code path, and
          observed vs. expected behavior) backed by file:line references.

          Do not post performance, maintainability, convention, or
          caller-compat findings under this preset. If you discover a
          severe problem in another category while reviewing for the named
          scope, you may still report it — the evidence bar is the same
          regardless of category — but do not seek it out.
        SCOPE
      when "thorough"
        <<~SCOPE.strip
          # Review Depth: Thorough

          Investigation scope is intentionally broad for this rule. Beyond
          the Balanced scope, also investigate caller compatibility and
          removed safeguards:
          - Caller compatibility: did this change break any other call site
            in the repo? Search the codebase for symbols you are modifying
            and follow each call.
          - Removed safeguards: was something protecting an invariant that is
            now gone (validation, transaction, lock, exception handler, env
            var check)? If the diff deletes a guard, look at what depended
            on it.
          - Optional extra search effort: where the question warrants it,
            spend additional budget on knowledge-base or repo-wide searches
            before deciding a comment is unwarranted.

          The evidence bar is identical to Focused and Balanced — every
          finding still needs concrete failure scenarios and file:line
          references. Thorough means deeper investigation, not more
          speculative comments.
        SCOPE
      else
        <<~SCOPE.strip
          # Review Depth: Balanced

          Investigation scope for this rule covers actionable:
          - Correctness and security findings with concrete failure scenarios.
          - Performance issues (algorithmic complexity, N+1 queries,
            unnecessary allocations, missing caching).
          - Maintainability concerns (clarity of intent, dead code,
            error-handling shape).
          - Project conventions the project has already declared through
            conventions, style guides, or prior reviews on this PR's
            neighborhood.

          Do not seek caller-compat or removed-safeguard investigations
          under this preset — those belong to Thorough.
        SCOPE
      end
    end

    def augment_prompt_for_enhance_issue_goal(agent_run, prompt)
      issue = agent_run.issue
      raise Temporalio::Error::ApplicationError.new(
        "Enhance-issue goal requires an associated issue",
        type: "MissingIssue",
        non_retryable: true
      ) unless issue

      prompt = inject_knowledge_into_prompt(prompt, issue, agent_run.project, agent_run)
      prompt = inject_body_integrity_note(prompt, issue)

      vars = {
        base_prompt: prompt,
        repo: validated_repo_name(agent_run),
        issue_number: issue.github_number.to_s
      }

      rendered = resolve_and_persist_goal_prompt(
        agent_run: agent_run,
        slug: ENHANCE_ISSUE_GOAL_PROMPT_SLUG,
        variables: vars,
        fallback_template: FALLBACK_ENHANCE_ISSUE_GOAL_PROMPT
      )

      maybe_assign_ab_test_variant(agent_run, ENHANCE_ISSUE_GOAL_PROMPT_SLUG, rendered, vars)
    end

    def resolve_and_persist_goal_prompt(agent_run:, slug:, variables:, fallback_template:)
      prompt_version = Prompts::Resolve.call(slug: slug, project: agent_run.project)

      rendered = if prompt_version
        agent_run.update!(prompt_version: prompt_version) unless agent_run.prompt_version_id
        prompt_version.render(variables)
      else
        Rails.logger.warn(
          message: "prompts.render_fallback",
          slug: slug,
          project_id: agent_run.project_id,
          reason: "no_active_version"
        )
        Prompts::Render.interpolate(fallback_template, variables)
      end

      prompt = append_missing_issue_goal_runtime_instructions(rendered, slug, variables)
      ProjectConventions::InjectIntoPrompt.call(prompt: prompt, project: agent_run.project)
    end

    def maybe_assign_ab_test_variant(agent_run, slug, rendered, vars)
      assignment = existing_ab_test_assignment(agent_run, slug)
      assignment ||= assign_running_ab_test(agent_run, slug)
      return rendered unless assignment

      variant_version = assignment.ab_test_variant.prompt_version
      agent_run.update!(prompt_version: variant_version)

      rendered_variant = variant_version.render(vars)
      append_missing_issue_goal_runtime_instructions(rendered_variant, slug, vars)
    end

    # Older stored issue-goal prompts may predate runtime-only additions such as
    # decomposition instructions or the non-interactive drafting guidance. Keep
    # those runs aligned with the current issue-goal contract by appending the
    # required guidance when the stored template cannot render it itself.
    def append_missing_issue_goal_runtime_instructions(rendered, slug, vars)
      return rendered unless slug == ISSUE_GOAL_PROMPT_SLUG

      prompt = append_prompt_section(rendered, Prompts::GoalCreateGithubIssue::DRAFTING_GUIDANCE)
      append_prompt_section(prompt, vars[:decomposition_instructions])
    end

    def append_prompt_section(rendered, addition)
      normalized_addition = addition.to_s.strip
      return rendered if normalized_addition.blank?
      return rendered if rendered.include?(normalized_addition)

      "#{rendered.rstrip}\n\n#{normalized_addition}"
    end

    def existing_ab_test_assignment(agent_run, slug)
      AbTestAssignment
        .joins(ab_test: :prompt)
        .includes(ab_test_variant: :prompt_version)
        .where(agent_run: agent_run, prompts: { slug: slug })
        .order(:id)
        .first
    end

    def assign_running_ab_test(agent_run, slug)
      prompt = Prompt.resolve(slug, project: agent_run.project)
      return nil unless prompt

      ab_test = prompt.ab_tests.running.first
      return nil unless ab_test

      AbTests::Assign.call(ab_test: ab_test, agent_run: agent_run)
    end

    # A cheap structural heuristic, not an LLM judgment (#3852) — computed in
    # code so the agent is told the body is broken as ground truth instead of
    # having to notice a garbled fragment on its own and guess at the intent.
    # @spec ISSUE-ENHANCEMENT-017
    def inject_body_integrity_note(prompt, issue)
      return prompt unless Issues::DetectTruncatedBody.call(issue.body)

      "#{prompt}\nNote: the issue body appears truncated or corrupted — it ends abruptly " \
        "without a complete sentence, code fence, or list item. Do not guess at the missing " \
        "intent or treat the fragment as the whole spec. Unless the repository or conversation " \
        "resolves it, say explicitly in your comment that the issue body appears truncated and " \
        "the original intent may be lost.\n"
    end

    def inject_knowledge_into_prompt(prompt, issue, project, agent_run)
      bundle = Knowledge::ContextBundle::Build.call(
        issue: issue,
        project: project,
        agent_run: agent_run,
        agent_run_id: agent_run.id
      )
      return prompt if bundle[:content].blank?

      "#{prompt}\n#{bundle[:content]}\n"
    end

    def validated_repo_name(agent_run)
      repo = agent_run.project.full_name
      unless repo.match?(%r{\A[A-Za-z0-9\-_.]+/[A-Za-z0-9\-_.]+\z})
        raise Temporalio::Error::ApplicationError.new(
          "Invalid repository name format: #{repo.inspect}",
          type: "InvalidRepoName",
          non_retryable: true
        )
      end
      repo
    end

    # Writes the given runner candidate's co-author trailer into the
    # container so the commit-msg hook uses it for subsequent intermediate
    # commits. When no runner record can be resolved from the candidate
    # (e.g. non-routing-key agent_type), the file is cleared so the hook
    # falls back to a no-op rather than silently using a stale trailer.
    def refresh_co_author_trailer(execution_environment, agent_run, runner_candidate, user)
      runner_record = resolve_runner_record_for_candidate(runner_candidate, user)
      Containers::GitOperations
        .new(container_service: execution_environment, agent_run: agent_run)
        .write_co_author_trailer(runner_record)
    end

    def resolve_runner_record_for_candidate(runner_candidate, user)
      runner_entry = runner_entry_for(runner_candidate, user)
      return runner_entry if runner_entry
      return nil unless user
      return nil if runner_candidate.blank?

      identifier = runner_candidate.to_s
      Runner.for_identifier(user, identifier) ||
        Runner.for_identifier(user, RunnerSupport.runner_key_for_agent_type(identifier))
    end

    def reconnect_container(agent_run)
      if agent_run.container_id.blank?
        raise Temporalio::Error::ApplicationError.new(
          "No container provisioned for agent run #{agent_run.id}",
          type: "ContainerNotProvisioned",
          non_retryable: true
        )
      end

      Containers::Provision.reconnect(
        agent_run: agent_run,
        container_id: agent_run.container_id
      )
    end

    def agent_timeout
      AGENT_TIMEOUT_DEFAULT
    end
  end
end
