# frozen_string_literal: true

module PartialCloseouts
  # Schedules one report-only audit after terminal closeout evidence appears,
  # and claims the next bounded retry for a transiently failed attempt
  # through the shared retry mechanism. The issue lock covers the
  # historical-attempt check and admission so overlapping sweeps cannot
  # schedule the same retry.
  # @spec PARTIAL-CLOSEOUT-037 PARTIAL-CLOSEOUT-048 PARTIAL-CLOSEOUT-051 PARTIAL-CLOSEOUT-056 PARTIAL-CLOSEOUT-066 TRUSTED-MEASUREMENTS-006
  class AutoAudit
    LEGACY_PHASE_DEFERRAL_ERROR = "Authorization for analyze_issue was withdrawn before the run started " \
      "(phase_disabled); it will be re-seeded when the phase permits it again"
    RETRYABLE_STATUSES = %w[failed timeout retried].freeze
    Result = Data.define(:agent_run, :code) do
      def scheduled? = agent_run.present?
    end
    RetryState = Data.define(:code, :attempts, :max_attempts)

    # Read persisted settings at admission rather than an earlier association cache.
    # @spec PARTIAL-CLOSEOUT-CONFIG-003 PARTIAL-CLOSEOUT-CONFIG-004
    def self.maximum_attempts(issue)
      persisted_project(issue)&.effective_acceptance_audit_max_attempts ||
        Project::DEFAULT_ACCEPTANCE_AUDIT_MAX_ATTEMPTS
    end

    # A run without an issue or project has no configured allowance, so the
    # project default applies.
    def self.persisted_project(issue)
      project_id = issue&.project_id
      return if project_id.blank?

      Project.uncached { Project.select(:id, :acceptance_audit_max_attempts).find_by(id: project_id) }
    end
    private_class_method :persisted_project

    def self.call(...) = new(...).call

    def initialize(issue:)
      @issue = issue
    end

    def call
      return result(:automation_disabled) unless Issues::AutoPickProjectGate.call(issue.project)

      issue.with_lock do
        return result(:issue_closed) unless issue.github_state == "open"
        status = Issues::CloseoutStatus.call(issue, acceptance_audit: true)
        return result(:not_stalled) unless stalled_or_refreshable?(status)
        recorded_scope = Assessment.recorded_scope_for(issue)
        assessment = Assessment.call(
          issue, evidence: status.evidence, technical_evidence: status.technical_evidence, recorded_scope:
        )
        recovery = RecoveredAuditInput.call(issue:, assessment:)
        return result(:assessment_current) unless AuditRefreshNeeded.call(issue:, assessment:, recovery:, recorded_scope:)
        return result(:blocked) if status.blockers.any? { |blocker| blocker.code != :human_prerequisite_notification }

        decision = retry_decision(assessment.current_source_revision, recovery, recorded_scope)
        return result(decision) if decision.is_a?(Symbol)
        return claim_retry(decision) if decision

        request = Issues::RequestAcceptanceAudit.call(issue:, actor: issue.project.effective_owner, origin: :automatic)
        Result.new(agent_run: request.agent_run, code: request.code)
      end
    end

    # Visible automatic-retry state for the issue's current evidence
    # generation: why automatic audits stopped, and how many attempts that
    # generation spent. nil when no terminal attempt exists yet.
    # @spec PARTIAL-CLOSEOUT-056 PARTIAL-CLOSEOUT-070
    def self.retry_state(issue)
      new(issue:).retry_state
    end

    # The acceptance-audit requests of one evidence generation.
    # @spec PARTIAL-CLOSEOUT-071
    def self.acceptance_audit_requests(issue, source_revision)
      IssueContinuationRequest.where(issue:)
        .where("evidence->>'source_revision' = ?", source_revision)
        .where("evidence->>'continuation_mode' = ?", "acceptance_audit")
    end

    # Every attempt already spent against one evidence generation, including
    # attempts made under an earlier approved intent.
    # @spec PARTIAL-CLOSEOUT-071
    def self.attempt_count(issue, source_revision)
      AgentRun.where(continuation_request_id: acceptance_audit_requests(issue, source_revision).select(:id)).count
    end

    def retry_state
      requests = acceptance_audit_requests(Assessment.source_revision_for(issue))
      attempts = audit_attempt_count(requests)
      return nil if attempts.zero?

      newest = audit_runs(requests, limit: 1).first
      return nil if newest.blank?
      if deferred_attempt?(newest)
        return nil if attempts < maximum_attempts

        return RetryState.new(code: :retry_exhausted, attempts:, max_attempts: maximum_attempts)
      end

      failure = AcceptanceAuditFailure.classify(newest)
      code = if attempts >= maximum_attempts
        failure == :transient_transport ? :retry_exhausted : failure
      else
        capacity_recovery(newest) || failure
      end
      RetryState.new(code: code, attempts: attempts, max_attempts: maximum_attempts)
    end

    private

    attr_reader :issue

    def maximum_attempts = @maximum_attempts ||= self.class.maximum_attempts(issue)

    # A human prerequisite notification remains an implementation and closure
    # hold. It is the one stale assessment blocker an audit may inspect so it
    # can determine the current supported recovery action (#5057).
    def stalled_or_refreshable?(status)
      return true if status.stalled?

      status.blockers.any? && status.blockers.all? do |blocker|
        blocker.code == :human_prerequisite_notification
      end
    end

    # Decides whether the current evidence generation's history admits
    # another attempt: a blocking Symbol, the transient-failed run to claim
    # through the shared mechanism, or nil for a fresh request under the
    # current approved intent.
    # @spec PARTIAL-CLOSEOUT-048 PARTIAL-CLOSEOUT-056 PARTIAL-CLOSEOUT-070 PARTIAL-CLOSEOUT-071
    def retry_decision(source_revision, recovery = nil, recorded_scope = nil)
      requests = acceptance_audit_requests(source_revision)
      intent_runs = audit_runs(requests, intent_revision: Assessment.intent_revision_for(issue))
      current_assessment = Assessment.call(issue, recorded_scope:)
      refresh_snapshot = current_assessment.assessment if refreshable_assessment?(current_assessment, recorded_scope)
      newest = intent_runs.first
      recovered = recovery&.recovered? || capacity_recovery(newest, recorded_scope)
      # A recovered input is a new bounded assessment, not a repeat of the
      # incomplete report that already exists for this generation.
      unless recovered
        repeatable = intent_runs.all? do |run|
          retryable_failure?(run) || refreshable_completion?(run, refresh_snapshot) || deferred_attempt?(run) ||
            capacity_recovery(run, recorded_scope)
        end
        return :already_audited unless repeatable
      end
      # The retry budget belongs to the source revision — the evidence
      # generation — not to the approved-intent revision. Any issue-body edit
      # changes the intent revision, so a budget keyed to it would let one edit
      # multiply the audit spend for the same evidence generation (#5002
      # review).
      attempt_count = audit_attempt_count(requests)
      return :retry_exhausted if attempt_count >= maximum_attempts
      return if newest.nil? || refreshable_completion?(newest, refresh_snapshot)

      return recover_deferral(newest) if deferred_attempt?(newest)
      return nil if recovered

      if newest.completed_at.blank? || newest.completed_at > AcceptanceAuditRetryJob.retry_delay(attempt_count + 1).ago
        arm_delayed_retry(newest, attempt_count + 1)
        return :retry_backoff
      end

      newest
    end

    # Only the latest capacity failure can earn a fresh audit.
    # A later failure retains its own retry policy.
    # @spec PARTIAL-CLOSEOUT-066
    def capacity_recovery(run, recorded_scope = nil)
      return unless run&.status == "failed"

      failure = run.reconciliation["acceptance_audit_failure"]
      return unless failure.is_a?(Hash)
      return unless failure["category"].in?(%w[recorded_scope_exceeds_limit configuration_error unsuccessful_response])
      return unless run.continuation_request&.evidence&.dig("intent_revision") == Assessment.intent_revision_for(issue)

      if failure["category"] == "recorded_scope_exceeds_limit"
        return :scope_capacity_recovered if scope_now_fits?(failure, recorded_scope)
      elsif memory_limit_increased?(run)
        return :memory_capacity_recovered
      end
      nil
    end

    def memory_limit_increased?(run)
      failure = AcceptanceAuditFailure.diagnostic_for(run)
      limit = Containers::StandaloneTextExecutor.memory_limit_for(run)
      Array(failure.dig("attempt_trace", "attempts")).any? do |attempt|
        previous = Integer(attempt["memory_limit_bytes"], 10, exception: false)
        attempt["oom_killed"] == "true" && previous&.positive? && previous < limit
      end
    end

    def scope_now_fits?(failure, recorded_scope)
      return false unless failure["stage"] == "inventory"

      field = Array(failure["invalid_fields"]).first
      return false unless field.is_a?(Hash) && field["path"] == "criteria.size"

      count = (recorded_scope || Assessment.recorded_scope_for(issue)).size
      count.between?(1, Assessment::MAX_CRITERIA) && field["actual"].to_s == count.to_s
    end

    # A queued audit the system cancelled before it started because its
    # execution authority was withdrawn. Pre-marker history uses the exact
    # old system value, never a prose match or a manual cancellation.
    # @spec PARTIAL-CLOSEOUT-070
    def deferred_attempt?(run)
      return false unless run.analyze_issue_goal? && run.status == "cancelled" && run.started_at.nil?

      run.external_metadata[AgentRun::AUTHORIZATION_WITHDRAWN_METADATA_KEY].present? ||
        (run.automatic? && run.error_message == LEGACY_PHASE_DEFERRAL_ERROR)
    end

    # A fresh request captures current authority without reviving the old
    # execution. An old delegated request cannot fall back after withdrawal.
    # @spec PARTIAL-CLOSEOUT-070
    def recover_deferral(run)
      return if AuditAuthority.authority_in_place?(issue:)
      return :closure_authority_withdrawn if run.continuation_request.evidence["closeout_policy_signature"].present?

      policy = AgentRuns::RecheckIssueEligibility.effective_policy_for(run)
      policy.reason if policy && !policy.permitted?
    end

    # A current but misbound completion spends an attempt like every other
    # report; it does not permanently suppress a bounded structural repair.
    # @spec STAGED-CLOSEOUT-ADOPTION-017
    def refreshable_completion?(run, snapshot)
      snapshot.present? && run.status == "completed" && run.reconciliation["assessment"] == snapshot
    end

    def refreshable_assessment?(assessment, recorded_scope)
      AuditRefreshNeeded.binding_repair?(issue:, assessment:) ||
        Assessment.provenance_mismatch?(assessment.assessment) ||
        (Assessment.current_inventory?(assessment.assessment) &&
          !Assessment.recorded_scope_complete?(issue:, assessment: assessment.assessment, recorded_scope:))
    end

    def retryable_failure?(run)
      run.status.in?(RETRYABLE_STATUSES) && AcceptanceAuditFailure.transient?(run)
    end

    # Claims the shared-mechanism retry under the issue lock this sweep
    # already holds. The claim re-runs the ordinary request path so every
    # normal guard is rechecked, marks the failed attempt retried, and
    # records successor lineage; sweep, delayed job, and operator requests
    # are idempotent because they converge on one open request.
    # @spec PARTIAL-CLOSEOUT-056
    def claim_retry(run)
      claim = RetryAcceptanceAudit.call(agent_run_id: run.id)
      return Result.new(agent_run: claim.successor, code: nil) if claim.claimed?

      result(claim.reason)
    end

    # Re-arms the delayed retry job from the sweep so a lost failure-time
    # schedule still recovers; GoodJob's concurrency key discards the
    # duplicate while the failure-time schedule is queued.
    def arm_delayed_retry(run, attempt)
      AcceptanceAuditRetryJob.set(wait: AcceptanceAuditRetryJob.retry_delay(attempt)).perform_later(run.id, attempt)
    rescue StandardError => error
      Rails.logger.warn(
        message: "partial_closeout.audit_retry_arm_failed",
        issue_id: issue.id,
        agent_run_id: run.id,
        error_class: error.class.name,
        error: error.message
      )
    end

    def acceptance_audit_requests(source_revision)
      self.class.acceptance_audit_requests(issue, source_revision)
    end

    # Every attempt against one evidence generation counts against the budget,
    # including attempts made under an earlier approved intent.
    def audit_attempt_count(requests)
      AgentRun.where(continuation_request_id: requests.select(:id)).count
    end

    # Attempts for one evidence generation, newest first. The approved-intent
    # filter also admits legacy audits that recorded their intent on the run's
    # persisted assessment instead of the request evidence.
    def audit_runs(requests, intent_revision: nil, limit: maximum_attempts)
      scope = AgentRun.where(continuation_request_id: requests.select(:id)).joins(:continuation_request)
      scope = scope.where(intent_revision_sql, revision: intent_revision) if intent_revision
      scope.order(id: :desc).limit(limit).to_a
    end

    def intent_revision_sql
      "issue_continuation_requests.evidence->>'intent_revision' = :revision OR " \
        "(issue_continuation_requests.evidence->>'intent_revision' IS NULL AND " \
        "(agent_runs.reconciliation #>> '{assessment,intent_revision}' = :revision OR " \
        "agent_runs.reconciliation->'assessment' IS NULL))"
    end

    def result(code) = Result.new(agent_run: nil, code:)
  end
end
