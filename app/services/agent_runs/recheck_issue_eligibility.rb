# frozen_string_literal: true

module AgentRuns
  # RDR-032: cancel stale eager auto-pick work so eligibility hooks can reseed it.
  # Internal Paid workflow state is not an eligibility exclusion. Existing-PR
  # repairs are distinct from source-issue replacement coding (#5273).
  # A paused PR defers its unclaimed automatic repair without losing queue age.
  # Manual requests and workflow owners retain their normal authorization.
  class RecheckIssueEligibility
    # RDR-077: goal -> automation capability, so the dequeue recheck asks the
    # same effective policy the entry points asked when the run was created.
    # @spec AUTOMATION-PHASES-013
    PHASE_CAPABILITIES = {
      "create_pr" => "auto_pick",
      "review" => "auto_scan_prs",
      "enhance_issue" => "auto_enhance",
      "analyze_issue" => "auto_enhance",
      "create_feature" => "create_feature",
      "create_issue" => "auto_pick"
    }.freeze

    FEATURE_ADMISSION_CANCELLATION_REASONS = {
      "issue_dependencies_incomplete" => "This issue has unresolved dependencies. Complete or remove its dependencies to start this run.",
      "in_tree_dependency_incomplete" => "This feature has incomplete prerequisite tasks. Complete the prerequisite tasks to start this run.",
      "feature_revising" => "This feature is being revised. Finish the revision and release the feature to start this run.",
      "feature_not_released" => "This feature is awaiting approval and release. Approve and release the feature to start this run.",
      "no_approved_revision" => "This feature has no approved repository revision. Record an approved revision and release the feature to start this run.",
      "confidence_readiness_incomplete" => "This feature has incomplete readiness requirements. Complete them and release the feature to start this run.",
      "confidence_release_held" => "This feature is awaiting readiness release. Complete its readiness requirements and release the feature to start this run."
    }.freeze

    DEFAULT_FEATURE_ADMISSION_CANCELLATION_REASON = "This feature is not ready to start this run. Review and resolve the feature's admission requirements, then start a new run."

    def self.call(...)
      new(...).call
    end

    def self.withdrawn_phase_policy(agent_run)
      return unless automatic_authorization?(agent_run)
      return unless Automation::RolloutGuard.enabled?(agent_run.project)

      policy = effective_policy_for(agent_run)
      policy if policy && !policy.permitted?
    end

    # One effective policy for a queued run's execution authority. A
    # report-only acceptance audit is a closeout report rather than issue
    # preparation: its authority is the delegated Merge/issue-closure policy
    # captured when the audit was admitted. Every other goal keeps the phase
    # that owns its capability.
    # @spec AUTOMATION-PHASES-020 PARTIAL-CLOSEOUT-070
    def self.effective_policy_for(agent_run)
      if acceptance_audit_run?(agent_run) && agent_run.issue
        delegated_authority = PartialCloseouts::AuditAuthority.call(
          issue: agent_run.issue, request: agent_run.continuation_request
        )
        return delegated_authority if delegated_authority
      end

      capability = PHASE_CAPABILITIES[agent_run.goal]
      return unless capability

      Automation::EffectivePolicy.call(
        project: agent_run.project.reload,
        phase: Automation::Phases.for_capability(capability),
        work_item: agent_run,
        trigger: :automatic
      )
    end

    # The durable typed provenance of a report-only acceptance audit: its
    # continuation request records the mode the run was authorized under.
    def self.acceptance_audit_run?(agent_run)
      agent_run.analyze_issue_goal? &&
        agent_run.continuation_request&.evidence&.fetch("continuation_mode", nil) == "acceptance_audit"
    end

    def initialize(agent_run, after_claim: false)
      @agent_run = agent_run
      @after_claim = after_claim
    end

    # Returns true when the scheduler must skip a cancelled or deferred run;
    # false when the run should proceed normally.
    def call # @spec EAGER-QUEUE-005 ISSUE-ENHANCEMENT-018
      return cancel_phase_unauthorized_run if phase_revoked?
      return cancel_feature_admission_denied_run if feature_admission_denied?
      return true if paused_pr_repair?
      return true if stale_technical_followup?
      return recheck_continuation if continuation_run?
      return recheck_automatic_enhancement_hold if automatic_enhancement_recheck?
      return true if produced_work_recovery_blocked?
      return cancel_produced_work_replacement if produced_work_replacement?
      return false unless recheck_applicable?
      return false if issue_still_eligible?

      cancel_run
    end

    private

    attr_reader :agent_run

    # @spec AUTO-MERGE-012
    def stale_technical_followup?
      return false unless agent_run.create_pr_goal? && agent_run.started_at.nil? && cancellable_before_execution?
      metadata = agent_run.external_metadata
      return false unless metadata.is_a?(Hash) && metadata.key?(PullRequests::TechnicalMergeBlockers::FOLLOWUP_METADATA_KEY)

      evidence = metadata[PullRequests::TechnicalMergeBlockers::FOLLOWUP_METADATA_KEY]
      unless issue&.is_pull_request? && issue.project_id == agent_run.project_id && issue.github_number == agent_run.source_pull_request_number
        cancel_run(reason: "Technical blocker follow-up target is unavailable.")
        return true
      end

      head = PullRequests::TechnicalMergeBlockers.followup_head(issue)
      return defer_technical_followup unless head
      agent_run.reload
      return true unless agent_run.started_at.nil? && cancellable_before_execution?
      return false if PullRequests::TechnicalMergeBlockers.followup_current?(issue: issue.reload, evidence:, head_sha: head)

      cancel_run(reason: "Technical blocker follow-up no longer matches the current PR head or blocker state.")
      true
    rescue Automation::Providers::RepositoryProvider::ProviderError => e
      Rails.logger.warn(message: "process_run_queue.technical_followup_deferred",
        agent_run_id: agent_run.id, issue_id: agent_run.issue_id, error_class: e.class.name)
      defer_claim
    rescue GithubClient::AuthenticationError => e
      log_failure(e)
      defer_claim
    end

    def defer_claim
      if after_claim?
        agent_run.with_lock do
          if agent_run.queued? && agent_run.started_at.nil? && agent_run.temporal_workflow_id == AgentRun::CLAIMED_SENTINEL
            agent_run.update!(temporal_workflow_id: nil)
          end
        end
      end
      true
    end

    # @spec AUTOMATION-ACTIVATION-004
    def paused_pr_repair?
      return false unless self.class.automatic_authorization?(agent_run) && agent_run.create_pr_goal? &&
        agent_run.queued? && agent_run.temporal_workflow_id.nil?

      prs = agent_run.project.issues.pull_requests_only
      target = if issue&.is_pull_request?
        prs.where(id: issue.id)
      else
        prs.local_repository.where(github_number: agent_run.source_pull_request_number)
      end
      if target.where(paused: true).exists?
        AdmissionInbox.publish(agent_run, "Pull request paused",
          "Unpause the pull request to resume this queued repair. Its queue position is preserved.")
        return true
      end

      AdmissionInbox.resolve(agent_run)
      false
    end

    def after_claim?
      @after_claim
    end

    # Authorization is rechecked before queued work starts. Disabling a phase
    # or revoking a grant prevents the queued run from starting; it never
    # terminates a run that already started. A manual queue priority alone
    # does not establish manual authorization: automated PR repairs can
    # inherit that priority from a failed manual run.
    # @spec AUTOMATION-PHASES-013
    def phase_revoked?
      @phase_policy = self.class.withdrawn_phase_policy(agent_run)
      @phase_policy.present?
    end

    def cancel_phase_unauthorized_run
      cancelled = cancel_run(reason: "Authorization for #{agent_run.goal} was withdrawn before the run started " \
                         "(#{@phase_policy.reason}); it will be re-seeded when the authority permits it again",
        deferral: true)
      if cancelled && !self.class.acceptance_audit_run?(agent_run)
        AdmissionInbox.publish(agent_run, "Automation authorization withdrawn",
          "Restore authorization for #{agent_run.goal.humanize} or choose a manual retry on the run page.")
      end
      cancelled
    end

    def continuation_run?
      agent_run.continuation_request_id.present? && agent_run.issue_id.present?
    end

    def recheck_applicable? # @spec EAGER-QUEUE-006 ISSUE-ENHANCEMENT-018 AUTOMATION-ACTIVATION-004
      return false unless agent_run.issue_id.present? && !agent_run.review_goal?

      agent_run.auto_pick? ||
        (automatic_source_issue_run? && Issues::CloseoutEvidence.call(issue.reload).present?)
    end

    # @spec EAGER-QUEUE-020
    def produced_work_recovery_blocked?
      source_id = agent_run.external_metadata[ProducedWorkRecovery::SOURCE_KEY]
      return false unless source_id

      source = issue&.auto_pick_create_pr_admission_hold
      unless agent_run.auto_pick? && agent_run.create_pr_goal? && automatic_source_issue_run? &&
          source&.id == source_id && source.branch_name == agent_run.external_metadata[ProducedWorkRecovery::BRANCH_KEY]
        cancel_run(reason: "The produced-work recovery no longer matches its source run.")
        return true
      end

      # The scheduler peeks before checking capacity. Only the claimed run
      # needs external reads, once, immediately before dispatch.
      @verified_recovery_source = source
      return false unless after_claim?

      recovery = ProducedWorkRecovery.new(issue:, project: agent_run.project, successor: agent_run)
      return false if recovery.verify(source)

      Issues::RecordProducedWorkHold.call(issue:, source:, reason: recovery.reason, evidence: recovery.evidence, evaluating_run: agent_run)
      return defer_claim if recovery.unavailable

      cancel_run(reason: "Produced-work recovery stopped: #{Issues::RecordProducedWorkHold.next_action(recovery.reason)}")
      true
    end

    # @spec EAGER-QUEUE-018
    def produced_work_replacement?
      return false unless agent_run.create_pr_goal? && automatic_source_issue_run?

      @produced_work_hold = issue.auto_pick_create_pr_admission_hold
      return false if @verified_recovery_source && @produced_work_hold == @verified_recovery_source

      @produced_work_hold.present? && @produced_work_hold.id != agent_run.id
    end

    # Ordinary analysis prepares implementation; report-only acceptance audits
    # use their scoped continuation path before this predicate. A run
    # scoped to an existing pull request — source_pull_request_number set,
    # or an issue row that is itself a PR — is an ordinary PR repair with
    # its own retry semantics, so both existing-PR controls must be clear.
    def automatic_source_issue_run?
      self.class.automatic_authorization?(agent_run) && agent_run.goal.in?(%w[create_pr analyze_issue]) && agent_run.issue_id.present? &&
        agent_run.source_pull_request_number.blank? && !issue.is_pull_request?
    end

    def cancel_produced_work_replacement
      cancelled = cancel_run(reason: produced_work_replacement_reason)
      AdmissionInbox.preserved_work(@produced_work_hold) if cancelled
      cancelled
    end

    def produced_work_replacement_reason
      return rate_limit_recovery_reason if @produced_work_hold.recoverable_rate_limited?

      artifact = @produced_work_hold.result_commit_sha || "observable implementation work"
      branch = @produced_work_hold.branch_name.presence || "the producer branch"
      "Automatic replacement was cancelled because create_pr run #{@produced_work_hold.id} preserved #{artifact} on #{branch}. " \
        "Resume its bounded recovery or publish and review that preserved result; do not start replacement coding."
    end

    def rate_limit_recovery_reason
      "Automatic replacement was cancelled because create_pr run #{@produced_work_hold.id} is awaiting in-place " \
        "rate-limit recovery, which owns re-queueing the preserved attempt; do not start replacement coding."
    end

    def automatic_enhancement_recheck?
      agent_run.automatic? && agent_run.enhance_issue_goal? && agent_run.issue_id.present?
    end

    def recheck_automatic_enhancement_hold
      return false unless Automation::Strategies::AutoPick::DefaultCandidateSource
        .effective_skip_label_hold?(agent_run.project, agent_run.issue_id)

      cancel_run(reason: "Automatic enhancement is held by an effective automatic-execution control at dequeue.")
    end

    def feature_admission_denied? # @spec FEATURE-APPROVAL-023
      return false unless agent_run.create_pr_goal? && agent_run.issue_id.present?

      @feature_admission = FeatureIntents::RunAdmission.call(issue: agent_run.issue)
      !@feature_admission.allowed?
    end

    def cancel_feature_admission_denied_run
      cancel_run(reason: feature_admission_cancellation_reason)
    end

    def feature_admission_cancellation_reason
      FEATURE_ADMISSION_CANCELLATION_REASONS.fetch(
        @feature_admission.code,
        DEFAULT_FEATURE_ADMISSION_CANCELLATION_REASON
      )
    end

    def issue_still_eligible?
      Automation::Strategies::AutoPick::DefaultCandidateSource
        .eligible_for_dequeue?(
          agent_run.project,
          agent_run.issue_id,
          excluding_run_id: agent_run.id
        )
    end

    # @spec PARTIAL-CLOSEOUT-005 PARTIAL-CLOSEOUT-006 PARTIAL-CLOSEOUT-041 PARTIAL-CLOSEOUT-047 PARTIAL-CLOSEOUT-051 PARTIAL-CLOSEOUT-064 PARTIAL-CLOSEOUT-075
    def recheck_continuation
      issue.reload
      request = agent_run.continuation_request
      return cancel_continuation("Continuation authorization is no longer open.") unless request&.open?
      if delegated_implementation_request?(request)
        return cancel_continuation("Delegated implementation authority is no longer current.") unless delegated_implementation_authorized?(request)
      elsif !(continuation_requester_authorized?(request) || delegated_acceptance_audit_authorized?(request))
        return cancel_continuation("Continuation requester no longer has execution authority.")
      end
      if issue.closeout_closing?
        return cancel_continuation("Continuation superseded: GitHub closure is in progress.")
      end
      return cancel_continuation("Continuation evidence generation changed.") unless continuation_evidence_digest(request) == request.evidence_digest
      if acceptance_audit_source_changed?(request)
        return cancel_continuation("Continuation technical evidence changed.")
      end

      # Manual-trigger runs bypass the scheduler's project-pause filters, so
      # explicit operator pauses are honored here instead — a continuation
      # never silently bypasses them (#4120).
      if issue.paused? || agent_run.project.paused? || agent_run.project.quality_paused_at.present?
        return cancel_continuation("Continuation superseded: an explicit operator pause is active.")
      end

      return cancel_continuation("Continuation is no longer eligible at dequeue.") unless continuation_eligible?(request)

      false
    end

    def continuation_evidence_digest(request)
      if request.evidence["continuation_mode"] == "acceptance_audit" && request.evidence["source_revision"].present?
        return PartialCloseouts::Assessment.source_revision_for(issue, technical_evidence: [])
      end

      Issues::CloseoutEvidence.call(issue).digest
    end

    def continuation_requester_authorized?(request)
      requester = request.requested_by
      requester && ProjectPolicy.new(requester, agent_run.project).run_agent?
    end

    # An automatically admitted acceptance audit executes under its captured
    # delegated closeout authority, not under the historical requester's
    # ordinary run permission. The same signature comparison used by the
    # phase recheck must still permit it at dequeue.
    def delegated_acceptance_audit_authorized?(request)
      return false unless agent_run.automatic? && self.class.acceptance_audit_run?(agent_run)

      PartialCloseouts::AuditAuthority.call(issue:, request:)&.permitted?
    end

    def delegated_implementation_authorized?(request)
      PartialCloseouts::ImplementationAuthority.call(issue:, request:)
    end

    def delegated_implementation_request?(request)
      agent_run.automatic? && agent_run.create_pr_goal? &&
        request.evidence["continuation_mode"] == "implementation" &&
        request.evidence["partial_closeout_gap_identity"].present?
    end

    def acceptance_audit_source_changed?(request)
      return false unless request.evidence["continuation_mode"] == "acceptance_audit"

      source_revision = request.evidence["source_revision"]
      source_revision.present? && source_revision != PartialCloseouts::Assessment.source_revision_for(issue)
    end

    def continuation_eligible?(request)
      Automation::Strategies::AutoPick::DefaultCandidateSource.eligible_for_dequeue?(
        agent_run.project, agent_run.issue_id, excluding_run_id: agent_run.id,
        continuation_authorized_issue_ids: [ request.issue_id ],
        acceptance_audit_authorized_issue_ids: acceptance_audit?(request) ? [ request.issue_id ] : []
      )
    end

    def acceptance_audit?(request)
      request.evidence["continuation_mode"] == "acceptance_audit" &&
        Issues::CloseoutStatus.acceptance_audit_prerequisite_refreshable?(issue)
    end

    def cancel_continuation(reason)
      request = agent_run.continuation_request
      cancelled = cancel_run(reason:)
      request&.supersede!(reason:) if cancelled
      cancelled
    end

    def issue = agent_run.issue

    # Cancel only queued runs. The scheduler may opt into the narrow
    # post-claim recheck while the run has its private claim sentinel, closing
    # the policy-change race between peek and claim. A workflow ID or running
    # status is already executing and remains owned by the normal lifecycle.
    def cancel_run(reason: nil, deferral: false)
      reason ||= "This issue is no longer eligible for automatic work. " \
                 "It will be queued again when it becomes eligible."

      cancelled = agent_run.with_lock do
        next false unless cancellable_before_execution?

        metadata = if deferral && self.class.acceptance_audit_run?(agent_run)
          { AgentRun::AUTHORIZATION_WITHDRAWN_METADATA_KEY => true }
        end
        agent_run.cancel!(error: reason, external_metadata: metadata)
      end

      log_cancelled if cancelled
      cancelled
    rescue => e
      log_failure(e)
      false
    end

    def cancellable_before_execution?
      return false unless agent_run.status == "queued"
      return true if agent_run.temporal_workflow_id.nil?

      after_claim? && agent_run.temporal_workflow_id == AgentRun::CLAIMED_SENTINEL
    end

    def log_cancelled
      Rails.logger.info(
        message: "process_run_queue.cancelled_ineligible_issue",
        agent_run_id: agent_run.id,
        project_id: agent_run.project_id,
        issue_id: agent_run.issue_id,
        goal: agent_run.goal
      )
    end

    def log_failure(error)
      Rails.logger.error(
        message: "process_run_queue.recheck_eligibility_failed",
        agent_run_id: agent_run.id,
        issue_id: agent_run.issue_id,
        error: error.message
      )
    end

    def self.automatic_authorization?(agent_run)
      agent_run.automatic? || agent_run.external_metadata["automatic_authorization"] ||
        (agent_run.manual? && agent_run.source_pull_request_number.present? && agent_run.initiating_user_id.nil?)
    end
  end
end
