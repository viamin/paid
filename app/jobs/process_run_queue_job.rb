# frozen_string_literal: true

require "digest/md5"
require "set"
require "temporalio/priority"

class ProcessRunQueueJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

  queue_as :within_30_seconds
  # Queue immediately after a caller persists work so the shared scheduler is
  # not held until an outer request or job transaction commits.
  # @spec PARTIAL-CLOSEOUT-067
  self.enqueue_after_transaction_commit = false
  # @spec RAILS-CONTROL-PLANE-044
  queue_with_priority(-10)

  # @spec RAILS-CONTROL-PLANE-053
  good_job_control_concurrency_with(
    enqueue_limit: 1,
    key: "process_run_queue"
  )

  # Advisory lock key derived from class name to avoid collisions with other locks.
  ADVISORY_LOCK_KEY = Digest::MD5.hexdigest("ProcessRunQueueJob").to_i(16) % (2**31 - 1)

  # Maximum consecutive workflow start failures before aborting the loop.
  # Prevents cascading failures when Temporal is down.
  MAX_CONSECUTIVE_FAILURES = 3

  # Maximum workflows started per perform invocation. Bounds how long
  # the advisory lock is held and prevents a single job run from
  # monopolizing queue processing under large backlogs.
  MAX_STARTS_PER_PERFORM = 20

  # Maximum loop iterations (including skips) per perform invocation.
  # Prevents unbounded scanning when a large queue has many runs that
  # can't start due to per-user capacity limits.
  MAX_ITERATIONS_PER_PERFORM = 100

  # Temporal priority keys default to the server-configured range 1..5.
  # Keep Paid's richer 11-tier dequeue ordering internal, then compress it
  # onto 5 wire priorities when starting workflows.
  TEMPORAL_PRIORITY_KEYS = {
    manual: 1,
    operator_coding: 2,
    dependency_bottleneck: 2,
    pr_p1: 3,
    pr_p2: 3,
    pr_p3: 3,
    pr_continue: 3,
    issue_p1: 4,
    issue_p2: 4,
    issue_p3: 5,
    auto_pick: 5
  }.freeze
  QUEUE_PARKING_EXECUTION_CONTROL_SCOPES = %w[global account project].freeze

  # Reason suffixes InfrastructureSpendGuard uses for a breach (see
  # Capacity::InfrastructureSpendGuard#evaluate); mirrors how
  # Capacity::RunAdmission#apply_infrastructure_safety_rails distinguishes a
  # spend-driven denial from a capacity-driven one.
  SPEND_DENIAL_REASON_PATTERN = /_infra_spend_(?:hourly|daily)_limit_exceeded\z/

  # Bounds how many Capacity::RunAdmission#pending_non_agent_reservations
  # entries reach a single log line, so a host with many waiting claims
  # cannot blow out log line size.
  MAX_LOGGED_PENDING_NON_AGENT_RESERVATIONS = 5

  def perform
    # Use a PostgreSQL advisory lock to ensure only one job processes the queue at a time.
    # If another instance is already running, this job exits immediately (no-op).
    acquired = ActiveRecord::Base.connection.select_value("SELECT pg_try_advisory_lock(#{ADVISORY_LOCK_KEY})")
    return unless acquired

    begin
      ExecutionAdmission::ReconcileRequests.call
      if (github_state = unavailable_github_state)
        log_github_unavailable(github_state)
        return
      end

      Capacity::InfrastructureSpendGuard.recover_global_daily_threshold!

      consecutive_failures = 0
      starts_count = 0
      iterations = 0
      @capacity_policies_by_host = {}
      @blocked_hardware_contexts = Set.new
      skipped_ids = Set.new
      skipped_image_ids = Set.new
      blocked_project_ids = Set.new
      blocked_user_ids = Set.new
      # Runner-agnostic queue (#2563): a runner id in this set means
      # "do not pick this runner again on this pass", not "skip the
      # run". Pinned runs whose runner is blocked are rerouted to a
      # healthy alternative; only when no alternative exists is the run
      # added to +skipped_ids+.
      blocked_runner_ids = Set.new
      # Maps reroute resolution context to its resolved alternative:
      # { runner_id:, agent_type:, from_key:, to_key: } or nil when no
      # healthy alternative exists. The cache is scoped to the blocked
      # runner plus the run's resolver inputs (project + goal), because
      # different projects/goals can legitimately resolve to different
      # healthy alternatives.
      reroute_cache = {}
      blocked_account_ids = Set.new
      blocked_account_create_pr_ids = Set.new
      blocked_account_dispatch_ids = Set.new
      execution_control_snapshot = execution_control_snapshot_for_queue
      docker_snapshots_by_host = {}
      base_reserved_agent_memory_bytes_by_host = {}
      started_reserved_agent_memory_bytes_by_host = Hash.new(0)
      admission_snapshot = Capacity::AdmissionSnapshot.capture(
        window_seconds: Capacity::InfrastructureLimits.current[:provisioning_rate_window_seconds]
      )
      capacity_accounting = {
        base_reserved: base_reserved_agent_memory_bytes_by_host,
        started_reserved: started_reserved_agent_memory_bytes_by_host,
        snapshot: admission_snapshot
      }
      AgentRuns::RefreshDependencyBottleneckPriority.call

      loop do
        iterations += 1
        break if iterations > MAX_ITERATIONS_PER_PERFORM
        # Peek at the next unclaimed queued run without claiming it, so we can check
        # per-user capacity before claiming. This avoids an unnecessary claim +
        # unclaim cycle (and its associated broadcasts/metrics) for runs that
        # can't start yet.
        next_run = next_execution_for_scheduler(
          skipped_image_ids:,
          skipped_ids:,
          blocked_project_ids:,
          blocked_user_ids:,
          blocked_account_ids:,
          blocked_account_create_pr_ids:,
          blocked_account_dispatch_ids:
        )

        if next_run.is_a?(ExecutionReservation)
          skipped_image_ids.add(next_run.id)
          image_result = ExecutionAdmission::AdmitImage.call(reservation: next_run)
          admission_snapshot.refresh_execution_promises!
          if image_result == :admitted
            admission_snapshot.record_admitted_image(next_run)
            starts_count += 1
            break if starts_count >= MAX_STARTS_PER_PERFORM
          end
          next
        end
        break unless next_run

        if next_run.selected_runner_only? && next_run.runner.nil?
          force_fail_run(next_run, error: "The selected runner no longer exists. Choose a runner and retry.")
          next
        end

        # RDR-032 dequeue-time eligibility recheck: cancel eagerly-seeded
        # runs whose issue lost eligibility after seeding (skip label,
        # paid_state skip, new blocking dependency, closed/completed, ...).
        # Re-enqueue hooks recreate the run if the issue becomes eligible
        # again. Done before capacity/docker checks so ineligible runs
        # don't consume expensive admission work.
        # @spec EAGER-QUEUE-005
        if AgentRuns::RecheckIssueEligibility.call(next_run)
          skipped_ids.add(next_run.id)
          next
        end

        # Delegated-work boundary recheck at dequeue: a bounded
        # authorization that was revoked, expired, or made stale after this
        # run was queued must not begin a new action. The queued run is
        # cancelled (freeing its unique active-run slot) and the failure is
        # routed to one focused Inbox decision. Runs queued by any path —
        # retries included — pass through here before starting.
        # @spec PROJECT-DELEGATION-004 @spec BOUNDED-PHASE-AUTHORIZATION-004
        if delegated_boundary_blocked?(next_run)
          skipped_ids.add(next_run.id)
          next
        end

        if (github_state = unavailable_github_state(next_run.project.github_health_endpoint))
          blocked_project_ids.add(next_run.project_id)
          log_github_unavailable(github_state, project_id: next_run.project_id)
          next
        end

        # @spec EXEC-DISABLE-002 — global/account/project controls park
        # unconditionally, independent of capacity, host, or runner. Checked
        # here, before admission, so parked runs skip the entire backend
        # scheduling / host placement / runner binding pipeline instead of
        # paying for it only to be parked afterward. This also keeps
        # runner-unbound runs unbound: AgentRuns::BindRunner (further down)
        # persists a runner_id as a side effect of resolution, which would
        # otherwise pin a parked run to a runner chosen before the control
        # cleared rather than one re-resolved at dispatch time.
        execution_control = queue_parking_execution_control_for(next_run, execution_control_snapshot)
        if execution_control
          park_run_for_execution_control(next_run, execution_control)
          skipped_ids.add(next_run.id)
          next
        end

        # Resolve the project owner for capacity checks. If the owner
        # can't be resolved, fail the run immediately rather than
        # skipping it — a nil owner would block auto-pick for other
        # users who may have capacity.
        user = next_run.project.effective_owner
        unless user
          if next_run.native_queue_run?
            force_fail_run(next_run, error: "Cannot resolve project owner for capacity check")
          elsif (run = AgentRun.claim_next_queued_run(target_id: next_run.id))
            force_fail_run(run, error: "Cannot resolve project owner for capacity check")
          end
          skipped_ids.add(next_run.id)
          next
        end

        expected_assignment = next_run.attributes.slice("runner_id", "agent_type", "external_metadata", "updated_at")
        unless next_run.native_queue_run?
          if next_run.runner_id && blocked_runner_ids.include?(next_run.runner_id)
            reroute_unavailable_runner(next_run, blocked_runner_ids, skipped_ids, reroute_cache,
              disabled_runner_ids: execution_control_snapshot[:disabled_runner_ids])
            next if skipped_ids.include?(next_run.id) || blocked_runner_ids.include?(next_run.runner_id)
            expected_assignment["external_metadata"] = next_run.external_metadata
          end
          next unless bind_queued_runner(next_run, blocked_runner_ids,
            disabled_runner_ids: execution_control_snapshot[:disabled_runner_ids])
        end

        # Verify a pinned runner before selecting a host. Auth-sensitive host
        # selection can otherwise reject every host for an unavailable runner
        # before the normal reroute path has a chance to bind its fallback.
        # @spec EXEC-DISABLE-003
        preflight_result = nil
        if next_run.runner_id && blocked_runner_ids.include?(next_run.runner_id)
          reroute_unavailable_runner(next_run, blocked_runner_ids, skipped_ids, reroute_cache,
            disabled_runner_ids: execution_control_snapshot[:disabled_runner_ids])
          next
        end
        unless next_run.native_queue_run?
          preflight_result = check_runner_preflight(next_run, user,
            disabled_runner_ids: execution_control_snapshot[:disabled_runner_ids])
          if preflight_result && !preflight_result.pass?
            log_preflight_skip(next_run, preflight_result)
            blocked_runner_ids.add(preflight_result.runner_id) if preflight_result.runner_id
            reroute_unavailable_runner(next_run, blocked_runner_ids, skipped_ids, reroute_cache,
              disabled_runner_ids: execution_control_snapshot[:disabled_runner_ids])
            next
          end
        end

        host_selection = queue_host_selection(next_run)
        unless host_selection.candidate_hosts.any?
          if host_selection.requirements_error.present?
            force_fail_run(next_run, error: host_selection.requirements_error)
            skipped_ids.add(next_run.id)
            next
          end

          log_host_selection_skip(next_run, host_selection)
          skipped_ids.add(next_run.id)
          next
        end

        selected_host, admission, host_placement_decision = select_host_admission(
          agent_run: next_run,
          user: user,
          host_selection: host_selection,
          docker_snapshots_by_host: docker_snapshots_by_host,
          base_reserved_agent_memory_bytes_by_host: base_reserved_agent_memory_bytes_by_host,
          started_reserved_agent_memory_bytes_by_host: started_reserved_agent_memory_bytes_by_host,
          admission_snapshot: admission_snapshot
        )
        unless admission[:allowed]
          if next_run.native_queue_run?
            TechnicalPrerequisites::ExecutionAdmission.record_deferral(
              agent_run: next_run, reason: admission[:reason], host: selected_host)
          end
          ExecutionAuditEvents::Lifecycle.record(
            event_name: "execution.rejected",
            actor_id: "process_run_queue",
            agent_run: next_run,
            backend: selected_host,
            metadata: {
              reason: admission[:reason],
              rate_limited_until: admission[:rate_limited_until]&.iso8601,
              selected_host: selected_host
            }
          )
          log_capacity_skip(next_run, admission, host_selection: host_selection, host_placement_decision: host_placement_decision)

          case admission[:reason]
          when "global_hard_ceiling"
            # Global limit exhausted — no further runs can start this pass
            # regardless of user/project/host. Break rather than next to avoid
            # needlessly scanning the rest of the queue.
            break
          when *Capacity::RunAdmission::HOST_LOCAL_DENIAL_REASONS
            subject = case admission[:reason]
            when "project_hard_ceiling" then [ :project, next_run.project_id ]
            when "host_hard_ceiling" then [ :account, next_run.project.account_id ]
            else [ :user, user.id ]
            end
            if every_host_denied_with?(host_placement_decision, admission[:reason])
              scopes = { user: blocked_user_ids, project: blocked_project_ids, account: blocked_account_ids }
              scopes.fetch(subject.first).add(subject.last)
            else
              @blocked_hardware_contexts.add([ *subject, selected_host ])
            end
            skipped_ids.add(next_run.id)
          when "create_pr_hard_ceiling"
            blocked_account_create_pr_ids.add(next_run.project.account_id)
          when "global_provisioning_rate_limit"
            park_run_for_capacity(next_run, admission[:rate_limited_until], admission[:reason])
            break
          # @spec CONTAINER-RUNTIME-055
          when "backing_storage_reserve_exhausted"
            park_run_for_capacity(next_run, admission[:rate_limited_until], admission[:reason])
          when "account_provisioning_rate_limit"
            park_run_for_capacity(next_run, admission[:rate_limited_until], admission[:reason])
            blocked_account_ids.add(next_run.project.account_id)
          when "project_provisioning_rate_limit"
            park_run_for_capacity(next_run, admission[:rate_limited_until], admission[:reason])
            blocked_project_ids.add(next_run.project_id)
          when ->(reason) { spend_capacity_denial?(reason) && admission[:rate_limited_until].present? }
            park_run_for_capacity(next_run, admission[:rate_limited_until], admission[:reason])
            block_scope_for_spend_denial(
              admission[:reason],
              project_id: next_run.project_id,
              account_id: next_run.project.account_id,
              blocked_project_ids: blocked_project_ids,
              blocked_account_ids: blocked_account_ids
            )
          else
            # Exclude the whole owner for the rest of this pass so a deep
            # backlog for a saturated user cannot consume the iteration budget
            # one queued row at a time.
            blocked_user_ids.add(user.id)
          end

          next
        end

        # @spec PARTIAL-CLOSEOUT-067
        if next_run.native_queue_run?
          skipped_ids.add(next_run.id)
          log_host_selection(next_run, host_selection, selected_host, admission, host_placement_decision: host_placement_decision)
          begin
            if TechnicalPrerequisites::ExecutionAdmission.dispatch(agent_run: next_run, host: selected_host,
              requested_resources: admission[:requested_resources])
              record_started_capacity(next_run, selected_host, admission, capacity_accounting)
              starts_count += 1
              consecutive_failures = 0
              break if starts_count >= MAX_STARTS_PER_PERFORM
            end
          rescue ActiveJob::EnqueueError => error
            TechnicalPrerequisites::ExecutionAdmission.record_deferral(agent_run: next_run, reason: "native_job_handoff_failed")
            Rails.logger.error(message: "process_run_queue.native_handoff_failed", agent_run_id: next_run.id, error_class: error.class.name)
            consecutive_failures += 1
            break if consecutive_failures >= MAX_CONSECUTIVE_FAILURES
          end
          next
        end

        # Resolve a runner for the queued run. Runner-agnostic (auto-pick)
        # runs are late-bound here from the healthy runner pool. Any run whose
        # pinned or just-bound runner is unavailable is *rerouted* to a healthy
        # alternative configured for the same context (agent runs only consider
        # agent-run-enabled runners). Weighting/preference is a soft preference
        # — availability is a hard filter that never blocks work from running.
        next unless bind_queued_runner(next_run, blocked_runner_ids,
          disabled_runner_ids: execution_control_snapshot[:disabled_runner_ids])

        # Auto-pick runs are unbound before host selection and receive their
        # runner here. Verify that late-bound runner before it can dispatch.
        # Pinned runners already passed the preflight above.
        unless preflight_result
          preflight_result = check_runner_preflight(next_run, user,
            disabled_runner_ids: execution_control_snapshot[:disabled_runner_ids])
          if preflight_result && !preflight_result.pass?
            log_preflight_skip(next_run, preflight_result)
            blocked_runner_ids.add(preflight_result.runner_id) if preflight_result.runner_id
            reroute_unavailable_runner(next_run, blocked_runner_ids, skipped_ids, reroute_cache,
              disabled_runner_ids: execution_control_snapshot[:disabled_runner_ids])
            next
          end
        end

        if next_run.runner_id && blocked_runner_ids.include?(next_run.runner_id)
          # Runner already failed preflight earlier this pass — reroute to a
          # healthy alternative without re-checking (preserves the bulk-skip
          # optimization for runs sharing one bad runner).
          reroute_unavailable_runner(next_run, blocked_runner_ids, skipped_ids, reroute_cache,
            disabled_runner_ids: execution_control_snapshot[:disabled_runner_ids])
          next
        end

        # Runner spend is enforced only after the run has a concrete runner for
        # this dispatch attempt. That means late-bound auto-pick runs flow
        # through the guard immediately below, while rerouted runs are re-queued
        # and re-enter the same guard on the next loop iteration before they can
        # dispatch on the newly bound runner.
        if (runner_spend_result = runner_infrastructure_spend_result(next_run, selected_host))
          log_runner_spend_skip(next_run, runner_spend_result)
          blocked_runner_ids.add(next_run.runner_id) if next_run.runner_id
          reroute_unavailable_runner(next_run, blocked_runner_ids, skipped_ids, reroute_cache,
            disabled_runner_ids: execution_control_snapshot[:disabled_runner_ids],
            available_at: runner_spend_result[:rate_limited_until],
            park_reason: runner_spend_result[:reason])
          next
        end

        dispatch_decision = dispatch_decision_for(next_run, blocked_account_dispatch_ids)
        next if dispatch_decision == :halt

        # User has capacity, runner passes preflight, and account has create_pr capacity — now atomically claim the run.
        # claim_next_queued_run returns nil if another process claimed or
        # transitioned this run between peek and claim. Skip it and continue
        # processing the queue rather than stopping entirely.
        begin
          agent_run = AgentRun.claim_next_queued_run(target_id: next_run.id,
            expected_attributes: expected_assignment,
            assignment: {
              runner_id: next_run.runner_id, agent_type: next_run.agent_type,
              external_metadata: next_run.external_metadata.merge("planned_container_host" => selected_host)
            })
        rescue ActiveRecord::RecordInvalid => e
          # The run is in a state that can never pass validation (e.g. an
          # agent_type that drifted out of AGENT_TYPES), so claiming it — which
          # calls update! and re-validates — raises RecordInvalid. Force-fail it
          # so it leaves the queue instead of stalling every dispatch tick
          # behind one unclaimable run.
          force_fail_run(next_run, error: "Unclaimable run: #{e.record.errors.full_messages.to_sentence}")
          skipped_ids.add(next_run.id)
          next
        end

        unless agent_run
          skipped_ids.add(next_run.id)
          next
        end

        # The first policy check protects the queue. Recheck immediately after
        # this scheduler owns the claim so a phase disablement or grant
        # revocation racing the claim cannot start a newly unauthorized run.
        # A claimed sentinel is not an executing workflow; running work remains
        # intentionally unaffected by later policy changes.
        # @spec AUTOMATION-PHASES-013
        if AgentRuns::RecheckIssueEligibility.call(agent_run, after_claim: true)
          skipped_ids.add(agent_run.id)
          next
        end

        # RDR-048 (#2947): do not persist container_host here. The planned
        # placement is forwarded into the workflow input and then into
        # Provision/ProvisionContainerActivity as a separate kwarg so the
        # container_host column is updated *only* once a backend creates
        # or claims a real resource. This avoids leaving the run pointing
        # at a host that never owned it when the budget check, workflow
        # start, or pool/provision step fails after this point.
        log_host_selection(agent_run, host_selection, selected_host, admission, host_placement_decision: host_placement_decision)
        result = start_claimed_run(
          agent_run,
          planned_container_host: selected_host,
          host_placement_decision: host_placement_decision,
          api_default_host: host_selection.selection_source == "api_default" ? selected_host : nil,
          requested_resources: admission[:requested_resources]
        )
        if result == :budget_blocked
          # Budget-blocked is not a workflow failure and not a real start —
          # skip capacity accounting and continue processing the queue.
          next
        elsif result
          # Stamp the half-open probe only after the run was claimed and its
          # workflow start is known to be proceeding. Stamping earlier would
          # advance last_probe_at even when the probe never dispatched (lost
          # claim or failed start), blocking every remaining queued run for
          # the full probe interval with zero recovery signal.
          mark_dispatched_probe(agent_run) if dispatch_decision == :allow_probe
          consecutive_failures = 0
          starts_count += 1
          record_started_capacity(agent_run, selected_host, admission, capacity_accounting)
          break if starts_count >= MAX_STARTS_PER_PERFORM
        else
          consecutive_failures += 1
          break if consecutive_failures >= MAX_CONSECUTIVE_FAILURES
        end
      end

    ensure
      ActiveRecord::Base.connection.execute("SELECT pg_advisory_unlock(#{ADVISORY_LOCK_KEY})") if acquired
    end
  end

  private

  def unavailable_github_state(endpoint = GithubHealthState::DEFAULT_ENDPOINT)
    state = GithubHealthState.find_by(endpoint: endpoint)
    return unless state

    state.check_circuit_recovery!
    state if state.unavailable?
  end

  def check_runner_preflight(agent_run, user, disabled_runner_ids: nil)
    runner = agent_run.runner
    return nil unless runner

    Runners::PreflightCheck.call(runner: runner, user: user, disabled_runner_ids: disabled_runner_ids)
  end

  # @spec EXEC-DISABLE-002 — only global/account/project controls park queued
  # runs before claim. Runner/backend controls are enforced later in the
  # preflight and placement paths so reroute/late-binding semantics still apply.
  def queue_parking_execution_control_for(agent_run, execution_control_snapshot)
    control = [
      execution_control_snapshot[:global],
      execution_control_snapshot[:accounts][agent_run.project.account_id],
      execution_control_snapshot[:projects][agent_run.project_id]
    ].compact.max_by(&:priority)
    return unless control

    control if QUEUE_PARKING_EXECUTION_CONTROL_SCOPES.include?(control.scope)
  end

  def execution_control_snapshot_for_queue
    controls = ExecutionControl.enabled.where(scope: ExecutionControl::SCOPES).to_a

    {
      global: controls.find { |control| control.scope == "global" },
      accounts: controls.select { |control| control.scope == "account" }.index_by(&:account_id),
      projects: controls.select { |control| control.scope == "project" }.index_by(&:project_id),
      disabled_runner_ids: controls.filter_map { |control| control.runner_id if control.scope == "runner" }.to_set
    }
  end

  # Reroutes a run whose pinned/bound runner is unavailable to a healthy
  # alternative configured for the same context. Weighting is a preference;
  # availability is a hard filter, so a rate-limited / circuit-open runner must
  # never block the run.
  #
  # Resolutions are cached per blocked runner + resolution context so that
  # multiple queued runs with the same resolver inputs share one resolver call
  # without leaking a reroute across projects/goals. When no healthy alternative
  # exists the run's original pin is *restored* (not silently downgraded) and
  # the run is skipped for the rest of this pass — the preferred runner is
  # retried on the next tick.
  #
  # @spec RUNNER-SCHED-008 — when no alternative is found because *every*
  # eligible runner is blocked by a time-window restriction, the run is parked
  # (rate_limited with +rate_limited_until+) until the earliest window opens
  # instead of being restored and churned on every queue pass. The parked_until
  # time is cached alongside reroute resolutions so runs sharing a reroute
  # context park without another resolver call.
  def reroute_unavailable_runner(agent_run, blocked_runner_ids, skipped_ids, reroute_cache, disabled_runner_ids: nil,
    available_at: nil, park_reason: nil)
    if agent_run.selected_runner_only? || agent_run.execution_assignment_owned?
      return park_run_for_capacity(agent_run, available_at, park_reason) if available_at && park_reason.present?
      return park_run_for_time_window(agent_run, available_at) if available_at

      return skipped_ids.add(agent_run.id)
    end

    original_id = agent_run.runner_id
    cache_key = reroute_cache_key(agent_run, original_id)
    snapshot_zdr_requirement!(agent_run)

    if reroute_cache.key?(cache_key)
      cached = reroute_cache[cache_key]
      return skipped_ids.add(agent_run.id) if cached.nil?
      if cached.key?(:parked_until)
        return park_run_for_capacity(agent_run, cached[:parked_until], cached[:park_reason]) if cached[:park_reason].present?

        return park_run_for_time_window(agent_run, cached[:parked_until])
      end
      return apply_cached_reroute(agent_run, cached) unless blocked_runner_ids.include?(cached[:runner_id])
    end

    agent_run.runner = nil
    if AgentRuns::BindRunner.call(agent_run: agent_run, exclude_runner_ids: blocked_runner_ids,
                                    disabled_runner_ids: disabled_runner_ids)
      cache_reroute_resolution(agent_run, original_id, cache_key, reroute_cache)
    else
      # @spec RUNNER-SCHED-008: when every alternative is time-window-blocked,
      # park the run until the earliest window opens so StaleRunDetectorJob
      # recovers it automatically, instead of restoring the pin and churning.
      #
      # Intentionally passes NO exclude list: the reroute no-alternative path is
      # reached because the pinned runner just failed preflight (time_window_blocked)
      # and was added to +blocked_runner_ids+. Excluding it here would hide it from
      # the "all runners blocked" check, so a user whose only runner carries a
      # time restriction would never park — they'd churn every pass. Rate-limited
      # runners in +blocked_runner_ids+ are NOT time-window-blocked, so counting
      # them (by not excluding) correctly suppresses parking while they recover.
      park_until = available_at || Runners::TimeWindowPark.call(agent_run)
      agent_run.runner_id = original_id
      if park_until
        if park_reason.present?
          park_run_for_capacity(agent_run, park_until, park_reason)
        else
          park_run_for_time_window(agent_run, park_until)
        end
        reroute_cache[cache_key] = { parked_until: park_until, park_reason: park_reason }
      else
        reroute_cache[cache_key] = nil
        skipped_ids.add(agent_run.id)
      end
    end
  end

  def snapshot_zdr_requirement!(agent_run)
    policy = agent_run.runner&.effective_privacy_policy(project: agent_run.project)
    return unless policy&.zdr_required
    return if agent_run.external_metadata.to_h["zdr_required"] == true

    # This requirement survives parking and retries even when the original
    # runner is later disabled. Only the privacy requirement is durable here.
    metadata = agent_run.external_metadata.to_h.merge("zdr_required" => true)
    updated = AgentRun.unclaimed.where(id: agent_run.id, external_metadata: agent_run.external_metadata)
      .update_all(external_metadata: metadata)
    agent_run.external_metadata = metadata if updated.positive?
  end

  def apply_cached_reroute(agent_run, cached)
    agent_run.assign_attributes(runner_id: cached[:runner_id], agent_type: cached[:agent_type])
    log_runner_reroute(agent_run, cached)
  end

  def cache_reroute_resolution(agent_run, original_id, cache_key, reroute_cache)
    from_key = runner_routing_key(original_id)
    to_key = runner_routing_key(agent_run.runner_id)
    reroute_cache[cache_key] = {
      runner_id: agent_run.runner_id, agent_type: agent_run.agent_type,
      from_key: from_key, to_key: to_key, logged_run_ids: Set.new
    }
    log_runner_reroute(agent_run, reroute_cache.fetch(cache_key))
  end

  def reroute_cache_key(agent_run, original_id)
    [ original_id, agent_run.project_id, agent_run.goal ]
  end

  def runner_routing_key(runner_id)
    Runner.find_by(id: runner_id)&.routing_key
  end

  def log_runner_reroute(agent_run, cached)
    return unless cached[:from_key] && cached[:to_key]
    return unless cached[:logged_run_ids].add?(agent_run.id)

    agent_run.log_runner_switch!(cached[:from_key], cached[:to_key], "dispatch_reroute")
  end

  def log_preflight_skip(agent_run, result)
    ExecutionAuditEvents::Lifecycle.record(event_name: "execution.rejected", actor_id: "process_run_queue",
      agent_run: agent_run, runner: agent_run.runner, metadata: { reason: result.reason })
    Rails.logger.info(
      message: "process_run_queue.preflight_skip",
      agent_run_id: agent_run.id,
      runner_id: result.runner_id,
      reason: result.reason,
      project_id: agent_run.project_id
    )
  end

  def runner_infrastructure_spend_result(agent_run, selected_host)
    return unless agent_run.runner

    result = Capacity::InfrastructureSpendGuard.call(
      account: agent_run.project.account,
      project: agent_run.project,
      agent_run: agent_run,
      runner: agent_run.runner,
      selected_host: selected_host
    )
    return if result[:allowed]
    return unless result[:spend_scope] == "runner"

    result
  end

  def log_runner_spend_skip(agent_run, result)
    Rails.logger.info(
      message: "process_run_queue.runner_spend_skip",
      agent_run_id: agent_run.id,
      project_id: agent_run.project_id,
      runner_id: agent_run.runner_id,
      reason: result[:reason],
      rate_limited_until: result[:rate_limited_until]&.iso8601
    )
  end

  def park_run_for_execution_control(agent_run, control)
    ExecutionControls::RunImpact.new(control: control).park_run!(agent_run)
    Rails.logger.info(
      message: "process_run_queue.execution_disabled",
      execution_control_id: control.id,
      scope: control.scope,
      mode: control.mode,
      agent_run_id: agent_run.id,
      project_id: agent_run.project_id
    )
  end

  def log_github_unavailable(state, project_id: nil)
    payload = {
      message: "process_run_queue.skipped_github_unavailable",
      reason: state.rate_limited? ? "rate_limited" : "circuit_open",
      available_at: state.rate_limited_until&.iso8601
    }
    payload[:project_id] = project_id if project_id
    Rails.logger.info(payload)
  end

  # Delegated-work boundary recheck at dequeue. Returns true when the run's
  # governing bounded authorization failed its recheck and the run must not
  # start; nil/permitted results (not delegated work, or still current)
  # proceed normally.
  # @spec BOUNDED-PHASE-AUTHORIZATION-006
  def delegated_boundary_blocked?(agent_run)
    result = Automation::DelegatedActionAdmission.call(
      project: agent_run.project,
      issue: agent_run.issue,
      pull_request_number: agent_run.source_pull_request_number,
      goal: agent_run.goal,
      action_evidence: agent_run.external_metadata.fetch("action_evidence", {}),
      boundary: :dequeue,
      trigger: agent_run.trigger_type
    )
    return false if result.nil? || result.permitted?

    cancel_run_for_delegated_boundary(agent_run, result)
    true
  end

  # Cancel only a queued, unclaimed run: a run another pass already claimed
  # is beginning its current atomic unit and keeps it. Cancelling (rather
  # than skipping) frees the unique active-run slot so the work item is not
  # wedged once the focused decision resolves the authorization.
  def cancel_run_for_delegated_boundary(agent_run, result)
    cancelled = agent_run.with_lock do
      next false unless agent_run.status == "queued" && agent_run.temporal_workflow_id.nil?

      agent_run.cancel!(
        error: "Delegated authorization failed its boundary recheck before start " \
               "(#{result.reasons.join(", ")}). A focused Inbox decision is waiting."
      )
    end
    Rails.logger.info(
      message: "process_run_queue.delegated_boundary_blocked",
      agent_run_id: agent_run.id,
      project_id: agent_run.project_id,
      issue_id: agent_run.issue_id,
      boundary: result.boundary,
      reasons: result.reasons.map(&:to_s),
      cancelled: cancelled
    )
  end

  # Late-binding could not resolve any runnable runner for the queued
  # run. The run stays queued for a later pass — once a healthy runner
  # is available, the resolver will pair it. This is the
  # runner-agnostic-queue equivalent of the pre-#2563 "no runner
  # available, schedule retry" path on the enqueue side.
  def log_no_runnable_runner(agent_run)
    ExecutionAuditEvents::Lifecycle.record(event_name: "execution.rejected", actor_id: "process_run_queue",
      agent_run: agent_run, metadata: { reason: "no_runnable_runner" })
    Rails.logger.info(
      message: "process_run_queue.no_runnable_runner",
      agent_run_id: agent_run.id,
      project_id: agent_run.project_id,
      intended_agent_type: agent_run.agent_type
    )
  end

  # @spec RUNNER-SCHED-008
  # Atomically transitions a queued run to rate_limited with
  # rate_limited_until set to the earliest time-window-open, so
  # StaleRunDetectorJob re-queues it automatically when the window passes.
  # Does NOT reset stale_requeue_count: that counter tracks how many times
  # the run has cycled through rate_limited recovery, and resetting it here
  # would defeat the MAX_RATE_LIMITED_REQUEUES exhaustion guard in
  # StaleRunDetectorJob#recover_rate_limited_run — a misconfigured runner
  # (e.g. all 24h blocked) would loop forever without ever failing.
  def park_run_for_time_window(agent_run, available_at)
    # Only transition an unclaimed queued run (temporal_workflow_id IS NULL).
    # Using nil rather than `where.not(temporal_workflow_id: CLAIMED_SENTINEL)`
    # because SQL `NULL != 'claimed'` evaluates to NULL (not TRUE), which would
    # exclude every unclaimed run and silently never park — defeating the guard.
    count = AgentRun.where(id: agent_run.id, status: "queued", temporal_workflow_id: nil)
      .update_all(
        status: "rate_limited",
        rate_limited_until: available_at,
        updated_at: Time.current
      )

    if count.positive?
      Rails.logger.info(
        message: "process_run_queue.time_window_parked",
        agent_run_id: agent_run.id,
        project_id: agent_run.project_id,
        rate_limited_until: available_at.iso8601
      )
    end
  end

  def park_run_for_capacity(agent_run, available_at, reason)
    return if available_at.blank?

    parked = false
    AgentRun.transaction do
      queued_run = AgentRun.scheduler_unclaimed.lock.find_by(id: agent_run.id)
      next unless queued_run

      metadata = queued_run.external_metadata.deep_dup
      metadata["capacity_park_reason"] = reason
      queued_run.update_columns(
        status: "rate_limited",
        rate_limited_until: available_at,
        external_metadata: metadata,
        updated_at: Time.current
      )
      parked = true
    end

    return unless parked

    Rails.logger.info(
      message: "process_run_queue.capacity_parked",
      agent_run_id: agent_run.id,
      project_id: agent_run.project_id,
      reason: reason,
      rate_limited_until: available_at.iso8601
    )
  end

  # build_host_admission_evaluations calls this once per *candidate* host, so
  # it always previews admission (no infrastructure-spend side effects — see
  # Capacity::RunAdmission.preview). Only the host that select_host_admission
  # ultimately chooses gets a real, side-effecting spend check, applied once
  # by finalize_infrastructure_spend!.
  def run_admission_for(agent_run, user, mode:, docker_snapshot:, reserved_agent_memory_bytes:, selected_host:, selected_host_limit:,
    admission_snapshot:)
    Capacity::RunAdmission.preview(
      user: user,
      project: agent_run.project,
      goal: agent_run.goal,
      agent_run: agent_run,
      mode: mode,
      docker_snapshot: docker_snapshot,
      reserved_agent_memory_bytes: reserved_agent_memory_bytes,
      selected_host: selected_host,
      selected_host_limit: selected_host_limit,
      admission_snapshot: admission_snapshot
    )
  end

  # Entry point used by #perform. Resolves the winning host/admission/decision
  # via #resolve_host_admission — which may speculatively preview several
  # candidate hosts — then finalizes the infrastructure-spend check for real,
  # exactly once, against only the host that was actually chosen. See
  # #finalize_infrastructure_spend! for why this two-step split exists.
  def select_host_admission(agent_run:, user:, host_selection:, docker_snapshots_by_host:,
    base_reserved_agent_memory_bytes_by_host:, started_reserved_agent_memory_bytes_by_host:, admission_snapshot:)
    selected_host, admission, decision = resolve_host_admission(
      agent_run: agent_run,
      user: user,
      host_selection: host_selection,
      docker_snapshots_by_host: docker_snapshots_by_host,
      base_reserved_agent_memory_bytes_by_host: base_reserved_agent_memory_bytes_by_host,
      started_reserved_agent_memory_bytes_by_host: started_reserved_agent_memory_bytes_by_host,
      admission_snapshot: admission_snapshot
    )

    finalize_infrastructure_spend!(agent_run: agent_run, user: user, selected_host: selected_host, admission: admission)

    [ selected_host, admission, decision ]
  end

  def resolve_host_admission(agent_run:, user:, host_selection:, docker_snapshots_by_host:,
    base_reserved_agent_memory_bytes_by_host:, started_reserved_agent_memory_bytes_by_host:, admission_snapshot:)
    return select_first_available_host_admission(
      agent_run: agent_run,
      user: user,
      host_selection: host_selection,
      mode: nil,
      docker_snapshots_by_host: docker_snapshots_by_host,
      base_reserved_agent_memory_bytes_by_host: base_reserved_agent_memory_bytes_by_host,
      started_reserved_agent_memory_bytes_by_host: started_reserved_agent_memory_bytes_by_host,
      admission_snapshot: admission_snapshot
    ) unless capacity_aware_host_selection?(host_selection, user)

    evaluations = build_host_admission_evaluations(
      agent_run: agent_run,
      user: user,
      host_selection: host_selection,
      mode: nil,
      docker_snapshots_by_host: docker_snapshots_by_host,
      base_reserved_agent_memory_bytes_by_host: base_reserved_agent_memory_bytes_by_host,
      started_reserved_agent_memory_bytes_by_host: started_reserved_agent_memory_bytes_by_host,
      admission_snapshot: admission_snapshot
    )

    # Intentional host-policy limits do not invalidate another host's metrics.
    balancing_evaluations = evaluations.reject { |evaluation| evaluation[:policy_limited] }
    policy_limited = balancing_evaluations.empty?
    if policy_limited || balancing_evaluations.any? { |evaluation| !capacity_snapshot_usable_for_balancing?(evaluation[:admission]) }
      selected_host, admission, manual_decision = select_first_available_host_admission(
        agent_run: agent_run,
        user: user,
        host_selection: host_selection,
        mode: UserSetting::RUN_CONCURRENCY_MODE_MANUAL,
        docker_snapshots_by_host: docker_snapshots_by_host,
        base_reserved_agent_memory_bytes_by_host: base_reserved_agent_memory_bytes_by_host,
        started_reserved_agent_memory_bytes_by_host: started_reserved_agent_memory_bytes_by_host,
        admission_snapshot: admission_snapshot
      )
      return [
        selected_host,
        admission,
        manual_decision.merge(
          decision_mode: "capacity_aware_fallback",
          fallback_reason: policy_limited ? "policy_limited" : "snapshot_unavailable",
          auto_evaluations: placement_evaluations_payload(evaluations)
        )
      ]
    end

    allowed_evaluations = evaluations.select { |evaluation| evaluation[:admission][:allowed] }
    chosen_evaluation = if allowed_evaluations.any?
      allowed_evaluations.max_by do |evaluation|
        admission = evaluation[:admission]
        [
          admission[:available_memory_bytes].to_i,
          admission[:host_available_slots].to_i,
          evaluation[:candidate_host].to_s == host_selection.requested_host.to_s ? 1 : 0,
          -evaluation[:index]
        ]
      end
    else
      evaluations.max_by do |evaluation|
        admission = evaluation[:admission]
        [
          admission[:available_memory_bytes].to_i,
          admission[:host_available_slots].to_i,
          evaluation[:candidate_host].to_s == host_selection.requested_host.to_s ? 1 : 0,
          -evaluation[:index]
        ]
      end
    end

    admission = chosen_evaluation.fetch(:admission)
    [
      chosen_evaluation.fetch(:candidate_host),
      admission,
      {
        decision_mode: "capacity_aware",
        requested_host: host_selection.requested_host,
        selected_host: chosen_evaluation.fetch(:candidate_host),
        selected_by_capacity: true,
        auto_evaluations: placement_evaluations_payload(evaluations),
        selected_snapshot_backend_identifier: admission[:snapshot_backend_identifier],
        selected_snapshot_at: admission[:snapshot_at],
        selected_available_memory_bytes: admission[:available_memory_bytes],
        selected_host_available_slots: admission[:host_available_slots]
      }
    ]
  end

  def select_first_available_host_admission(agent_run:, user:, host_selection:, mode:, docker_snapshots_by_host:,
    base_reserved_agent_memory_bytes_by_host:, started_reserved_agent_memory_bytes_by_host:, admission_snapshot:)
    evaluations = build_host_admission_evaluations(
      agent_run: agent_run,
      user: user,
      host_selection: host_selection,
      mode: mode,
      docker_snapshots_by_host: docker_snapshots_by_host,
      base_reserved_agent_memory_bytes_by_host: base_reserved_agent_memory_bytes_by_host,
      started_reserved_agent_memory_bytes_by_host: started_reserved_agent_memory_bytes_by_host,
      admission_snapshot: admission_snapshot
    )

    chosen_evaluation = nil
    evaluations.each do |evaluation|
      chosen_evaluation = evaluation
      break if evaluation[:admission][:allowed]
      break unless Capacity::RunAdmission::HOST_LOCAL_DENIAL_REASONS.include?(evaluation[:admission][:reason]) && host_selection.fallback_enabled?
    end
    chosen_evaluation ||= evaluations.first

    [
      chosen_evaluation[:candidate_host],
      chosen_evaluation[:admission],
      {
        decision_mode: mode == UserSetting::RUN_CONCURRENCY_MODE_MANUAL ? "manual" : "first_healthy",
        requested_host: host_selection.requested_host,
        selected_host: chosen_evaluation[:candidate_host],
        selected_by_capacity: false,
        auto_evaluations: placement_evaluations_payload(evaluations)
      }
    ]
  end

  def build_host_admission_evaluations(agent_run:, user:, host_selection:, mode:, docker_snapshots_by_host:,
    base_reserved_agent_memory_bytes_by_host:, started_reserved_agent_memory_bytes_by_host:, admission_snapshot:)
    # @spec CONTAINER-RUNTIME-090
    host_selection.candidate_hosts.each_with_index.map do |candidate_host, index|
      policy = policy_decision_for(user, candidate_host)
      if policy&.capacity_blocked?
        log_capacity_blocked(user, policy, selected_host: candidate_host)
        next {
          candidate_host: candidate_host,
          index: index,
          policy_limited: true,
          admission: {
            allowed: false, reason: "insufficient_docker_capacity",
            selected_host: candidate_host, snapshot_available: false,
            docker_degraded_reasons: policy.degraded_reasons,
            available_memory_bytes: 0, host_available_slots: 0
          }
        }
      end

      policy_limited = user.settings.run_concurrency_auto? && !policy&.auto_allowed
      host_mode = mode
      if policy_limited
        host_mode = UserSetting::RUN_CONCURRENCY_MODE_MANUAL
        log_capacity_policy_manual_mode(user, policy, selected_host: candidate_host) if policy
      end
      sampled_auto_candidate = user.settings.run_concurrency_auto?
      docker_snapshot = sampled_auto_candidate ? docker_snapshot_for_host(candidate_host, docker_snapshots_by_host) : nil
      admission = run_admission_for(
        agent_run,
        user,
        mode: host_mode,
        docker_snapshot: docker_snapshot,
        reserved_agent_memory_bytes: queue_reserved_agent_memory_bytes(
          user,
          base_reserved_agent_memory_bytes_by_host,
          started_reserved_agent_memory_bytes_by_host,
          mode: sampled_auto_candidate ? UserSetting::RUN_CONCURRENCY_MODE_AUTO : host_mode,
          selected_host: candidate_host
        ),
        selected_host: candidate_host,
        selected_host_limit: Containers.host_registry.host_limit_for(candidate_host),
        admission_snapshot: admission_snapshot
      )

      {
        candidate_host: candidate_host,
        index: index,
        policy_limited: policy_limited,
        admission: admission
      }
    end
  end

  # resolve_host_admission previews the spend guard once per *candidate* host
  # (see #run_admission_for) so an expensive speculative host never publishes
  # notifications, writes audit events, or flips the global emergency control
  # before a cheaper candidate is chosen instead — otherwise those side
  # effects could fire for a host that is never actually used (see review on
  # #3416 / #3581). Once the winning host is known, re-run the real spend
  # guard here so a genuine breach against the *selected* host is still
  # recorded, exactly once per admission decision.
  #
  # Spend accrues monotonically within a single queue pass, so this real
  # check can only confirm — never overturn — a preview denial reached
  # moments earlier; it is skipped entirely when the preview never reached
  # the spend guard (i.e. some other capacity ceiling already denied first).
  def finalize_infrastructure_spend!(agent_run:, user:, selected_host:, admission:)
    return unless selected_host
    return unless spend_guard_reached?(admission)

    result = Capacity::InfrastructureSpendGuard.call(
      account: user.account,
      project: agent_run.project,
      agent_run: agent_run,
      selected_host: selected_host
    )
    return if result[:allowed]

    admission[:allowed] = false
    admission[:reason] = result[:reason]
    admission[:available_slots] = 0
    admission[:rate_limited_until] = result[:rate_limited_until]
    admission.merge!(result.except(:allowed, :reason, :rate_limited_until))
  end

  def spend_guard_reached?(admission)
    admission[:allowed] || spend_capacity_denial?(admission[:reason])
  end

  def spend_capacity_denial?(reason)
    reason.to_s.match?(SPEND_DENIAL_REASON_PATTERN)
  end

  def block_scope_for_spend_denial(reason, project_id:, account_id:, blocked_project_ids:, blocked_account_ids:)
    case reason.to_s
    when /\Aglobal_/
      nil
    when /\Aaccount_/
      blocked_account_ids.add(account_id)
    when /\Aproject_/
      blocked_project_ids.add(project_id)
    end
  end

  def capacity_aware_host_selection?(host_selection, user)
    host_selection.capacity_aware? &&
      !host_selection.explicit? &&
      user.settings.run_concurrency_auto?
  end

  def capacity_snapshot_usable_for_balancing?(admission)
    admission[:snapshot_available] && admission[:snapshot_at].present? &&
      Array(admission[:docker_degraded_reasons]).exclude?("stale_cache")
  end

  def placement_evaluations_payload(evaluations)
    evaluations.map do |evaluation|
      admission = evaluation.fetch(:admission)
      {
        host: evaluation.fetch(:candidate_host),
        allowed: admission[:allowed],
        reason: admission[:reason],
        available_memory_bytes: admission[:available_memory_bytes],
        host_available_slots: admission[:host_available_slots],
        snapshot_available: admission[:snapshot_available],
        snapshot_backend_identifier: admission[:snapshot_backend_identifier],
        snapshot_at: admission[:snapshot_at],
        docker_reason: admission[:docker_reason],
        docker_degraded_reasons: admission[:docker_degraded_reasons]
      }.compact
    end
  end

  def docker_snapshot_for_host(candidate_host, docker_snapshots_by_host)
    docker_snapshots_by_host[candidate_host] ||= Capacity::DockerSnapshot.fetch(
      backend: Containers.backend_for(candidate_host)
    )
  end

  def log_capacity_blocked(user, policy_decision, selected_host:)
    Rails.logger.info(
      message: "process_run_queue.capacity_blocked",
      user_id: user.id,
      selected_host: selected_host,
      mode: policy_decision.mode,
      environment: policy_decision.environment,
      reasons: policy_decision.blocked_reasons.map(&:code)
    )
  end

  def log_capacity_policy_manual_mode(user, policy_decision, selected_host:)
    Rails.logger.info(
      message: "process_run_queue.capacity_policy_manual_mode",
      user_id: user.id,
      selected_host: selected_host,
      mode: policy_decision.mode,
      environment: policy_decision.environment,
      reasons: policy_decision.blocked_reasons.map(&:code)
    )
  end

  def queue_reserved_agent_memory_bytes(user, base_reserved_agent_memory_bytes_by_host, started_reserved_agent_memory_bytes_by_host, mode:, selected_host:)
    effective_mode = mode || user.settings.run_concurrency_mode
    return unless effective_mode == UserSetting::RUN_CONCURRENCY_MODE_AUTO
    base_reserved = base_reserved_agent_memory_bytes_by_host[selected_host]
    started_reserved = started_reserved_agent_memory_bytes_by_host[selected_host].to_i
    return if base_reserved.nil? && started_reserved.zero?

    base_reserved.to_i + started_reserved
  end

  def log_capacity_skip(agent_run, admission, host_selection:, host_placement_decision:)
    Rails.logger.info(
      message: "process_run_queue.capacity_denied",
      agent_run_id: agent_run.id,
      project_id: agent_run.project_id,
      goal: agent_run.goal,
      requested_host: host_selection.requested_host,
      selected_host: admission[:selected_host],
      host_active_count: admission[:host_active_count],
      host_max_concurrent_runs: admission[:host_max_concurrent_runs],
      host_available_slots: admission[:host_available_slots],
      selection_source: host_selection.selection_source,
      fallback_policy: host_selection.fallback_policy,
      candidate_hosts: host_selection.candidate_hosts,
      fallback_chain: host_selection_fallback_chain(host_selection),
      reason: admission[:reason],
      mode: admission[:mode],
      available_slots: admission[:available_slots],
      global_active_count: admission[:global_active_count],
      global_max_concurrent_executions: admission[:global_max_concurrent_executions],
      global_available_slots: admission[:global_available_slots],
      effective_max_concurrent_runs: admission[:effective_max_concurrent_runs],
      hardware_scope: admission[:hardware_scope],
      tenant_user_scope: admission[:tenant_user_scope],
      tenant_user_active_count: admission[:tenant_user_active_count],
      tenant_user_max_concurrent_runs: admission[:tenant_user_max_concurrent_runs],
      available_memory_bytes: admission[:available_memory_bytes],
      estimated_memory_per_run_bytes: admission[:estimated_memory_per_run_bytes],
      reserved_agent_memory_bytes: admission[:reserved_agent_memory_bytes],
      pending_non_agent_memory_bytes: admission[:pending_non_agent_memory_bytes],
      pending_non_agent_reservation_count: admission[:pending_non_agent_reservations]&.size,
      pending_non_agent_reservations: logged_pending_non_agent_reservations(admission),
      requested_cpu_quota: admission[:requested_cpu_quota],
      requested_memory_bytes: admission[:requested_memory_bytes],
      requested_disk_bytes: admission[:requested_disk_bytes],
      current_global_requested_cpu_quota: admission[:current_global_requested_cpu_quota],
      current_global_requested_memory_bytes: admission[:current_global_requested_memory_bytes],
      current_global_requested_disk_bytes: admission[:current_global_requested_disk_bytes],
      global_requested_cpu_quota_limit: admission[:global_requested_cpu_quota_limit],
      global_requested_memory_bytes_limit: admission[:global_requested_memory_bytes_limit],
      global_requested_disk_bytes_limit: admission[:global_requested_disk_bytes_limit],
      current_host_requested_cpu_quota: admission[:current_host_requested_cpu_quota],
      current_host_requested_memory_bytes: admission[:current_host_requested_memory_bytes],
      current_host_requested_disk_bytes: admission[:current_host_requested_disk_bytes],
      host_requested_cpu_quota_limit: admission[:host_requested_cpu_quota_limit],
      host_requested_memory_bytes_limit: admission[:host_requested_memory_bytes_limit],
      host_requested_disk_bytes_limit: admission[:host_requested_disk_bytes_limit],
      current_global_provisionings_per_window: admission[:current_global_provisionings_per_window],
      current_account_provisionings_per_window: admission[:current_account_provisionings_per_window],
      current_project_provisionings_per_window: admission[:current_project_provisionings_per_window],
      global_provisionings_per_window_limit: admission[:global_provisionings_per_window_limit],
      account_provisionings_per_window_limit: admission[:account_provisionings_per_window_limit],
      project_provisionings_per_window_limit: admission[:project_provisionings_per_window_limit],
      rate_limited_until: admission[:rate_limited_until]&.iso8601,
      snapshot_backend_identifier: admission[:snapshot_backend_identifier],
      docker_degraded_reasons: admission[:docker_degraded_reasons],
      docker_reason: admission[:docker_reason],
      degraded: admission[:degraded] == true,
      placement_decision_mode: host_placement_decision[:decision_mode],
      placement_selected_by_capacity: host_placement_decision[:selected_by_capacity] == true
    )
  end

  # Bounded, scheduler-owned-identifier-only view of
  # Capacity::RunAdmission#pending_non_agent_reservations for operators
  # diagnosing a denial held by pending non-agent work (e.g. #5520).
  def logged_pending_non_agent_reservations(admission)
    Array(admission[:pending_non_agent_reservations]).first(MAX_LOGGED_PENDING_NON_AGENT_RESERVATIONS)
  end

  def log_host_selection_skip(agent_run, host_selection)
    Rails.logger.info(
      message: "process_run_queue.host_unavailable",
      agent_run_id: agent_run.id,
      project_id: agent_run.project_id,
      requested_host: host_selection.requested_host,
      selection_source: host_selection.selection_source,
      fallback_policy: host_selection.fallback_policy,
      fallback_chain: host_selection_fallback_chain(host_selection),
      compatibility_failures: host_selection.compatibility_failures,
      health_failures: host_selection.health_failures
    )
  end

  def log_host_selection(agent_run, host_selection, selected_host, admission, host_placement_decision:)
    Rails.logger.info(
      message: "process_run_queue.host_selected",
      agent_run_id: agent_run.id,
      project_id: agent_run.project_id,
      goal: agent_run.goal,
      requested_host: host_selection.requested_host,
      selected_host: selected_host,
      selection_source: host_selection.selection_source,
      selection_reason: host_selection_reason(host_selection, selected_host, host_placement_decision: host_placement_decision),
      fallback_policy: host_selection.fallback_policy,
      fallback_chain: host_selection_fallback_chain(host_selection),
      candidate_hosts: host_selection.candidate_hosts,
      compatibility_failures: host_selection.compatibility_failures,
      health_failures: host_selection.health_failures,
      host_active_count: admission[:host_active_count],
      host_max_concurrent_runs: admission[:host_max_concurrent_runs],
      host_available_slots: admission[:host_available_slots],
      placement_decision_mode: host_placement_decision[:decision_mode],
      placement_selected_by_capacity: host_placement_decision[:selected_by_capacity] == true,
      selected_available_memory_bytes: admission[:available_memory_bytes],
      snapshot_backend_identifier: admission[:snapshot_backend_identifier]
    )
  end

  def host_selection_reason(host_selection, selected_host, host_placement_decision:)
    return "policy_fallback" if host_placement_decision[:fallback_reason] == "policy_limited"
    return "capacity_fallback" if host_placement_decision[:decision_mode] == "capacity_aware_fallback"
    return "capacity_aware" if host_placement_decision[:selected_by_capacity]
    return "fallback" if selected_host.to_s != host_selection.requested_host.to_s

    host_selection.selection_source
  end

  def host_selection_fallback_chain(host_selection)
    [
      host_selection.requested_host,
      *host_selection.candidate_hosts,
      *host_selection.compatibility_failures.keys,
      *host_selection.health_failures.keys
    ].compact_blank.uniq
  end

  # Returns the dispatch circuit-breaker decision for the next queued run:
  #   :dispatch    — breaker closed; dispatch normally
  #   :allow_probe  — breaker half-open; this run is a probe candidate, to be
  #                   recorded only once it has actually dispatched (see below)
  #   :halt         — breaker open or recently probed; block the run
  # The decision (rather than a boolean) is returned so the caller can stamp
  # the probe after the run is claimed and started. Stamping earlier — inside
  # this check — would advance last_probe_at even when the probe never
  # dispatched, blocking recovery for the full probe interval.
  def dispatch_decision_for(agent_run, blocked_account_dispatch_ids)
    account = agent_run.project.account
    # Once an account is halted in this pass, every remaining queued run for
    # it must stay blocked — returning :dispatch here would let the next run
    # bypass the breaker and dispatch after only a single run was skipped.
    return :halt if blocked_account_dispatch_ids.include?(account.id)

    decision = ::AgentRuns::DispatchCircuitBreaker.probe_decision(account)

    if decision == :halt
      blocked_account_dispatch_ids.add(account.id)
      Rails.logger.info(
        message: "process_run_queue.dispatch_halted",
        agent_run_id: agent_run.id,
        account_id: account.id
      )
    elsif decision == :allow_probe
      Rails.logger.info(
        message: "process_run_queue.dispatch_probe",
        agent_run_id: agent_run.id,
        account_id: account.id
      )
    end
    decision
  end

  # Records the half-open probe on the breaker only after the run was
  # actually claimed and its workflow start is known to be proceeding.
  def mark_dispatched_probe(agent_run)
    ::AgentRuns::DispatchCircuitBreaker
      .new(agent_run.project.account)
      .mark_probe_dispatched!(agent_run_id: agent_run.id)
  end

  def start_claimed_run(agent_run, planned_container_host: nil, host_placement_decision: nil, api_default_host: nil,
    requested_resources: nil)
    admission = FeatureIntents::RunAdmission.call(issue: agent_run.issue) if agent_run.create_pr_goal? && agent_run.issue
    # @spec CONFIDENCE-DELIVERY-009 — a queued confidence-delivery run retains
    # its immutable admission snapshot. A revised scope must get a fresh run
    # rather than changing the scope of this unstarted run at dispatch.
    # approved_design_revision is nil on runs queued before this column
    # existed; treat that as the legacy-compatible state (base_commit_sha
    # already carried provenance for those runs) rather than cancelling them.
    if admission && (!admission.allowed? || (admission.revision && agent_run.base_commit_sha != admission.revision) ||
      (admission.revision && agent_run.approved_design_revision.present? &&
        agent_run.approved_design_revision != admission.revision) ||
      (admission.snapshot.present? && agent_run.confidence_delivery_snapshot != admission.snapshot))
      agent_run.cancel!(error: admission.reason || "Feature intent revision changed before dispatch.")
      return :feature_intent_held
    end

    snapshot_admitted_intent!(agent_run) if admission&.allowed?

    ConfigurationBundles::AssignToRun.call(agent_run: agent_run) if agent_run.configuration_bundle.blank?

    budget_result = CostBudgets::Check.call(agent_run.project)
    unless budget_result[:allowed]
      agent_run.fail!(error: "Budget enforcement: #{budget_result[:reason]}")
      Rails.logger.warn(
        message: "process_run_queue.budget_blocked",
        agent_run_id: agent_run.id,
        reason: budget_result[:reason]
      )
      return :budget_blocked
    end

    workflow_input = {
      project_id: agent_run.project_id,
      agent_type: agent_run.agent_type,
      agent_run_id: agent_run.id,
      goal: agent_run.goal
    }
    workflow_input[:issue_id] = agent_run.issue_id if agent_run.issue_id
    continuation_mode = agent_run.continuation_request&.evidence&.fetch("continuation_mode", nil)
    workflow_input[:continuation_mode] = continuation_mode if continuation_mode.present?
    workflow_input[:custom_prompt] = agent_run.custom_prompt if agent_run.custom_prompt.present?
    workflow_input[:source_pull_request_number] = agent_run.source_pull_request_number if agent_run.source_pull_request_number
    workflow_input[:container_host] = planned_container_host if planned_container_host.present?
    plan_docs = agent_run.external_metadata["plan_docs"]
    workflow_input[:plan_docs] = plan_docs if plan_docs.present?

    workflow_id = "queued-#{agent_run.project_id}-#{agent_run.id}-#{Time.current.to_i}"

    # RDR-048 (#2947): record the host this run was admitted against and clear
    # any default container_host so AgentRun.active_count_for_host attributes
    # this claimed run to the correct per-host ceiling before a backend creates
    # or claims a real resource. The container_host column is restored only by
    # a real provision/pool result (see AgentRun#provision_new_container); the
    # planned host in external_metadata is the source of truth for capacity
    # accounting until then. Without this, a run admitted for a remote host
    # would be charged to the local bucket (via its blank container_host) and
    # not to the remote host, allowing the queue to over-admit remotes while
    # starving the local host in a single pass.
    # @spec TEMPORAL-ORCHESTRATION-005 — admission flips the run to running so
    # provisioning/setup/preflight counts as active execution for visibility
    # and capacity accounting. Keep started_at tied to actual agent execution
    # in RunAgentActivity so max_execution_seconds and stale-running thresholds
    # do not start burning down during Temporal admission/provisioning.
    update_attributes = {
      temporal_workflow_id: workflow_id,
      status: "running",
      completed_at: nil,
      external_metadata: admitted_api_runner_metadata(agent_run, api_default_host)
    }
    if planned_container_host.present?
      update_attributes[:container_host] = nil
      update_attributes[:external_metadata] = update_attributes[:external_metadata].merge({
        "planned_container_host" => planned_container_host
      }).tap do |metadata|
        metadata["host_placement_decision"] = serialize_host_placement_decision(host_placement_decision) if host_placement_decision.present?
      end
    end

    if requested_resources.present?
      update_attributes[:external_metadata] = update_attributes[:external_metadata].merge(
        "requested_resources" => requested_resources.stringify_keys.merge(
          "workload_requested" => Capacity::RequestedResources.workload_requested?(
            agent_run.external_metadata["requested_resources"]
          )
        )
      )
    end

    # Write the planned workflow_id before starting the workflow so
    # StaleRunDetectorJob can cancel an orphaned workflow even if the
    # process crashes between start_workflow and the DB write.
    # Queue admission is an infrastructure transition, so skip unrelated
    # validations that may have drifted since the run was created while
    # still saving normally to fire after_commit broadcasts/followups.
    agent_run.assign_attributes(**update_attributes)
    agent_run.save!(validate: false)

    # Keep temporal_workflow_id set on failure — if start_workflow raises
    # due to a network timeout, the workflow may have started server-side.
    # Leaving the ID allows StaleRunDetectorJob to find and cancel the
    # potentially-orphaned workflow rather than losing track of it.
    workflow_handle = start_workflow!(
      agent_run,
      workflow_input: workflow_input,
      workflow_id: workflow_id
    )
    return false unless workflow_handle

    return false unless record_provisioning_start_after_start(
      agent_run,
      workflow_id: workflow_id,
      workflow_handle: workflow_handle,
      planned_container_host: planned_container_host
    )

    ExecutionAuditEvents::Lifecycle.record(
      event_name: "execution.admitted",
      actor_id: "process_run_queue",
      agent_run: agent_run,
      backend: planned_container_host,
      correlation_id: workflow_id,
      metadata: {
        selected_host: planned_container_host
      }
    )

    Rails.logger.info(
      message: "process_run_queue.started_queued_run",
      agent_run_id: agent_run.id,
      workflow_id: workflow_id
    )
    true
  end

  def snapshot_admitted_intent!(agent_run)
    snapshot = FeatureIntents::AdmittedIntentContext.capture(issue: agent_run.issue)
    return if snapshot.blank? || agent_run.external_metadata["admitted_intent"].present?

    agent_run.update!(external_metadata: agent_run.external_metadata.merge("admitted_intent" => snapshot))
  end

  # @spec OBSERVABILITY-002 — record provisioning_started_at and
  # spend metadata only after Temporal accepted the workflow start so
  # failed dispatch attempts do not create phantom infrastructure spend.
  # @spec TEMPORAL-ORCHESTRATION-019
  def record_provisioning_start!(agent_run, planned_container_host)
    started_at = Time.current
    agent_run.with_lock do
      metadata = agent_run.external_metadata.merge(
        "provisioning_started_at" => started_at.iso8601,
        "infrastructure_spend" => {
          "rate_cents_per_hour" => Capacity::InfrastructureLimits.rate_cents_per_hour(host: planned_container_host),
          "projection_seconds" => Capacity::InfrastructureLimits.current(host: planned_container_host)[:infra_spend_projection_seconds]
        }
      )

      agent_run.update_columns(
        provisioning_started_at: started_at,
        external_metadata: metadata,
        updated_at: Time.current
      )
    end
  end

  def start_workflow!(agent_run, workflow_input:, workflow_id:)
    Paid.temporal_client.start_workflow(
      Workflows::AgentExecutionWorkflow,
      workflow_input,
      id: workflow_id,
      task_queue: Paid.agent_task_queue,
      priority: temporal_priority_for(agent_run)
    )
  rescue => e
    keep_run_claimed_for_cleanup(agent_run, error: "Failed to start workflow: #{e.message}")
    Rails.logger.error(
      message: "process_run_queue.start_failed",
      agent_run_id: agent_run.id,
      workflow_id: workflow_id,
      error: e.message
    )
    false
  end

  def record_provisioning_start_after_start(agent_run, workflow_id:, workflow_handle:, planned_container_host:)
    record_provisioning_start!(agent_run, planned_container_host)
  rescue => e
    error = "Failed to persist provisioning metadata after workflow start: #{e.message}"
    cancellation_outcome = cancel_started_workflow(workflow_handle, agent_run, workflow_id)
    if cancellation_outcome == :confirmed
      force_fail_run(agent_run, error: error)
    else
      keep_run_claimed_for_cleanup(agent_run, error: error)
    end
    Rails.logger.error(
      message: "process_run_queue.provisioning_metadata_persist_failed",
      agent_run_id: agent_run.id,
      workflow_id: workflow_id,
      error: e.message,
      cleanup_pending: cancellation_outcome != :confirmed
    )
    false
  end

  def cancel_started_workflow(workflow_handle, agent_run, workflow_id)
    workflow_handle.cancel
    :confirmed
  rescue Temporalio::Error::RPCError => e
    raise unless e.code == Temporalio::Error::RPCError::Code::NOT_FOUND

    Rails.logger.info(
      message: "process_run_queue.provisioning_metadata_cancel_not_found",
      agent_run_id: agent_run.id,
      workflow_id: workflow_id
    )
    :pending_cleanup
  rescue => e
    Rails.logger.warn(
      message: "process_run_queue.provisioning_metadata_cancel_failed",
      agent_run_id: agent_run.id,
      workflow_id: workflow_id,
      error_class: e.class.name,
      error: e.message
    )
    :pending_cleanup
  end

  # Queue-start failures are infrastructure failures, not business-rule
  # transitions. Skip validations so unrelated model state cannot strand
  # the run in queued, but still save normally so after_commit hooks
  # broadcast the terminal status and enqueue finished-run followups.
  # Bundled with #1041 because knowledge fallback testing surfaced this
  # stranded-run bug; splitting would leave the failure path broken on main.
  def force_fail_run(agent_run, error:)
    agent_run.reload
    agent_run.assign_attributes(
      status: "failed",
      completed_at: Time.current,
      error_message: error,
      duration_seconds: agent_run.duration
    )
    agent_run.save!(validate: false)
  end

  # When workflow start or immediate post-start cleanup cannot be confirmed,
  # keep the run in claimed-queued state so StaleRunDetectorJob retries the
  # cancellation before this run can be started again.
  def keep_run_claimed_for_cleanup(agent_run, error:)
    agent_run.assign_attributes(
      status: "queued",
      completed_at: nil,
      error_message: error,
      duration_seconds: nil
    )
    agent_run.save!(validate: false)
  end

  # Manual-only passes avoid policy sampling; measured safety denials remain
  # effective for later owners on the same backend.
  def policy_decision_for(user, host)
    @capacity_policies_by_host ||= {}
    return @capacity_policies_by_host[host] if @capacity_policies_by_host.key?(host)
    return unless user.settings.run_concurrency_auto?

    snapshot = Capacity::DockerSnapshot.call(backend: Containers.backend_for(host))
    @capacity_policies_by_host[host] = Capacity::Policy.call(snapshot: snapshot, ci: ENV["CI"].present?)
  rescue => e
    Rails.logger.warn(
      message: "process_run_queue.capacity_policy_unavailable",
      selected_host: host,
      error: e.class.name,
      detail: e.message,
      reason: Capacity::BlockedReason[:policy_unknown].code
    )
    @capacity_policies_by_host[host] = nil
  end

  def serialize_host_placement_decision(decision)
    decision.deep_dup.tap do |payload|
      payload["requested_host"] = payload.delete(:requested_host) if payload.key?(:requested_host)
      payload["selected_host"] = payload.delete(:selected_host) if payload.key?(:selected_host)
      payload["decision_mode"] = payload.delete(:decision_mode) if payload.key?(:decision_mode)
      payload["selected_by_capacity"] = payload.delete(:selected_by_capacity) if payload.key?(:selected_by_capacity)
      payload["fallback_reason"] = payload.delete(:fallback_reason) if payload.key?(:fallback_reason)
      payload["auto_evaluations"] = payload.delete(:auto_evaluations) if payload.key?(:auto_evaluations)
      payload["selected_snapshot_backend_identifier"] = payload.delete(:selected_snapshot_backend_identifier) if payload.key?(:selected_snapshot_backend_identifier)
      payload["selected_snapshot_at"] = payload.delete(:selected_snapshot_at)&.iso8601 if payload.key?(:selected_snapshot_at)
      payload["selected_available_memory_bytes"] = payload.delete(:selected_available_memory_bytes) if payload.key?(:selected_available_memory_bytes)
      payload["selected_host_available_slots"] = payload.delete(:selected_host_available_slots) if payload.key?(:selected_host_available_slots)
    end
  end

  def temporal_priority_for(agent_run)
    Temporalio::Priority.new(
      priority_key: TEMPORAL_PRIORITY_KEYS.fetch(agent_run.queue_priority_tier),
      fairness_key: temporal_fairness_key_for(agent_run)
    )
  end

  def record_started_capacity(agent_run, host, admission, accounting)
    if admission[:snapshot_available]
      accounting[:base_reserved][host] ||= admission[:reserved_agent_memory_bytes].to_i - accounting[:started_reserved][host]
    end
    accounting[:started_reserved][host] += admission[:estimated_memory_per_run_bytes].to_i
    accounting[:snapshot].record_started_run(agent_run, host:, started_at: agent_run.provisioning_started_at || Time.current)
  end

  # @spec CONTAINER-RUNTIME-089
  def bind_queued_runner(agent_run, blocked_runner_ids, disabled_runner_ids:)
    return true unless agent_run.runner_unbound?

    runner = AgentRuns::BindRunner.call(agent_run: agent_run,
      exclude_runner_ids: blocked_runner_ids, disabled_runner_ids: disabled_runner_ids)
    return true if runner

    park_until = Runners::TimeWindowPark.call(agent_run, exclude_runner_ids: blocked_runner_ids)
    if park_until
      park_run_for_time_window(agent_run, park_until)
    else
      log_no_runnable_runner(agent_run)
    end
    false
  end

  # @spec CONTAINER-RUNTIME-089
  def admitted_api_runner_metadata(agent_run, planned_host)
    metadata = agent_run.external_metadata
    return metadata if agent_run.container_id.present? || AgentRun::LIGHTWEIGHT_GOALS.include?(agent_run.goal) || !agent_run.runner&.api_key?
    return metadata if planned_host.blank?

    selection = agent_run.container_host_selection
    return metadata if selection["explicit_host"].present? || selection["preferred_host"].present?

    metadata.merge(
      "requested_runner_selection_mode" => metadata["runner_selection_mode"],
      "runner_selection_mode" => "selected_only",
      "container_host_selection" => {
        "preferred_host" => planned_host, "fallback" => "disabled", "source" => "api_runner_default"
      }
    )
  end

  def queue_host_selection(agent_run)
    performance = agent_run.external_metadata.dig(TechnicalPrerequisites::RECIPE_KEY, "performance_measurement")
    if agent_run.native_queue_run? && performance&.fetch("requires_browser", false)
      Containers::BackendScheduler.call(agent_run:, additional_capabilities: [ :browser_sidecar ])
    else
      Containers::BackendScheduler.call(agent_run:)
    end
  end

  def next_queued_run_for_scheduler(skipped_ids:, blocked_project_ids:, blocked_user_ids:, blocked_account_ids:,
    blocked_account_create_pr_ids:, blocked_account_dispatch_ids:)
    scheduler_account_heads(skipped_ids:, blocked_project_ids:, blocked_user_ids:, blocked_account_ids:,
      blocked_account_create_pr_ids:, blocked_account_dispatch_ids:)
      .order(*cross_account_scheduler_order).first
  end

  def next_execution_for_scheduler(skipped_image_ids:, **filters)
    images = ExecutionAdmission::AdmitImage.requests(excluded_ids: skipped_image_ids.to_a)
    return next_queued_run_for_scheduler(**filters) if images.empty?

    ExecutionAdmission::SelectExecution.call(agent_heads: scheduler_account_heads(**filters).to_a, image_requests: images)
  end

  def scheduler_account_heads(skipped_ids:, blocked_project_ids:, blocked_user_ids:, blocked_account_ids:,
    blocked_account_create_pr_ids:, blocked_account_dispatch_ids:)
    ranked_scope = schedulable_queue_scope(
      skipped_ids: skipped_ids,
      blocked_project_ids: blocked_project_ids,
      blocked_user_ids: blocked_user_ids,
      blocked_account_ids: blocked_account_ids,
      blocked_account_create_pr_ids: blocked_account_create_pr_ids,
      blocked_account_dispatch_ids: blocked_account_dispatch_ids
    ).select("#{account_scheduler_rank_sql} AS account_queue_rank")

    AgentRun.from("(#{ranked_scope.to_sql}) agent_runs")
      .where(account_queue_rank: 1)
  end

  # Each account first picks its own queue head using its configured mode.
  # Cross-account competition stays mode-neutral, so one tenant enabling
  # strict priority cannot globally reorder another tenant's work.
  def account_scheduler_rank_sql
    <<~SQL.squish
      ROW_NUMBER() OVER (
        PARTITION BY projects.account_id
        ORDER BY
          CASE
            WHEN #{queue_fairness_mode_sql} = 'fair_share'
            THEN COALESCE(project_active_counts.project_active_count, 0)
          END ASC NULLS LAST,
          CASE
            WHEN #{queue_fairness_mode_sql} = 'fair_share'
            THEN COALESCE(user_active_counts.user_active_count, 0)
          END ASC NULLS LAST,
          #{AgentRun::QUEUE_PRIORITY_CASE_SQL} ASC,
          #{AgentRun::IN_PROGRESS_CASE_SQL} ASC,
          #{AgentRun::GOAL_PRIORITY_CASE_SQL} ASC,
          #{AgentRun::REVIEW_PICKUP_PRIORITY_CASE_SQL} ASC,
          agent_runs.created_at ASC,
          agent_runs.id ASC
      )
    SQL
  end

  def schedulable_queue_scope(skipped_ids:, blocked_project_ids:, blocked_user_ids:, blocked_account_ids:,
    blocked_account_create_pr_ids:, blocked_account_dispatch_ids:)
    scope = AgentRun.unclaimed_with_priority
      .joins(project: :account)
      .joins("LEFT JOIN tenant_settings ON tenant_settings.account_id = projects.account_id")
      .where(accounts: { scheduler_paused_at: nil })
      .where(projects: { scheduler_paused_at: nil })
      .where("agent_runs.trigger_type = 'manual' OR projects.quality_paused_at IS NULL")
      .where("agent_runs.trigger_type = 'manual' OR projects.paused = FALSE")
    scope = exclude_saturated_hardware_contexts(scope)
    scope = scope.where.not(id: skipped_ids.to_a) if skipped_ids.any?
    scope = scope.where.not(project_id: blocked_project_ids.to_a) if blocked_project_ids.any?
    scope = scope.where("project_owner.user_id NOT IN (?)", blocked_user_ids.to_a) if blocked_user_ids.any?
    scope = scope.where.not(projects: { account_id: blocked_account_ids.to_a }) if blocked_account_ids.any?
    scope = scope.where.not(projects: { account_id: blocked_account_dispatch_ids.to_a }) if blocked_account_dispatch_ids.any?
    if blocked_account_create_pr_ids.any?
      scope = scope.where(
        "agent_runs.goal != 'create_pr' OR projects.account_id NOT IN (?)",
        blocked_account_create_pr_ids.to_a
      )
    end
    scope
  end

  def every_host_denied_with?(decision, reason)
    denied_hosts = Array(decision[:auto_evaluations]).filter_map do |evaluation|
      evaluation[:host].to_s if evaluation[:allowed] == false && evaluation[:reason] == reason
    end.to_set
    hosts = Containers.host_registry.hosts
    hosts.any? && hosts.all? { |host| denied_hosts.include?(host.identifier) }
  end

  # @spec CONTAINER-RUNTIME-075
  def exclude_saturated_hardware_contexts(scope)
    (@blocked_hardware_contexts || []).each do |subject, subject_id, host|
      owner_condition = case subject
      when :project then "projects.id = :subject_id"
      when :user then "project_owner.user_id = :subject_id"
      when :account then "projects.account_id = :subject_id"
      else raise ArgumentError, "Unknown hardware exclusion scope"
      end
      host_selection = "agent_runs.external_metadata->'container_host_selection'"
      explicit = "NULLIF(#{host_selection}->>'explicit_host', '')"
      preferred = "NULLIF(#{host_selection}->>'preferred_host', '')"
      selected = "CASE WHEN agent_runs.goal IN (:text_only_goals) THEN :default_host ELSE COALESCE(#{explicit}, #{preferred}, :default_host) END"
      # Only text_only_goals are actually forced onto :default_host with no
      # real fallback (BackendScheduler#backend_compatibility_for rejects any
      # other backend for them). Other lightweight goals keep automatic
      # fallback, so they must not be treated as bound to :default_host here.
      bound = "(#{explicit} IS NOT NULL OR agent_runs.goal IN (:text_only_goals) OR COALESCE(NULLIF(#{host_selection}->>'fallback', ''), :default_fallback) = 'disabled')"
      backend = Containers.backend_for(host)
      scope = scope.where.not([
        "#{bound} AND #{owner_condition} AND #{selected} IN (:host_identifiers)",
        { subject_id: subject_id, host_identifiers: backend.all_host_identifiers,
          text_only_goals: AgentRun::TEXT_ONLY_GOALS,
          default_host: Containers.host_registry.default_host,
          default_fallback: Containers.host_registry.fallback_policy }
      ])
    end
    scope
  end

  def queue_fairness_mode_sql
    "COALESCE(tenant_settings.queue_fairness_mode, '#{TenantSetting::DEFAULT_QUEUE_FAIRNESS_MODE}')"
  end

  def cross_account_scheduler_order
    [
      Arel.sql("agent_runs.project_active_count ASC"),
      Arel.sql("agent_runs.user_active_count ASC"),
      Arel.sql("agent_runs.queue_priority ASC"),
      Arel.sql("CASE WHEN agent_runs.source_pull_request_number IS NOT NULL THEN 0 ELSE 1 END ASC"),
      Arel.sql("agent_runs.goal_priority ASC"),
      Arel.sql("CASE WHEN agent_runs.goal = 'review' THEN 0 ELSE 1 END ASC"),
      { created_at: :asc, id: :asc }
    ]
  end

  def temporal_fairness_key_for(agent_run)
    agent_run.project.account_id.to_s
  end
end
