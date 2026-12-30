# frozen_string_literal: true

module PartialCloseouts
  # Queues a recovery request once and records its acceptance without claiming work.
  class RequestSourceClosureRecovery
    Result = Data.define(:status, :event, :reason) do
      def queued? = status == :queued
      def queued_without_audit? = status == :queued_without_audit
      def enqueue_failed? = status == :enqueue_failed
      def not_waiting? = status == :not_waiting
      def not_admitted? = status == :not_admitted
    end

    def self.call(...) = new(...).call

    def initialize(agent_run:, actor:, boundary:, expected_revision: nil)
      @agent_run = agent_run
      @actor = actor
      @boundary = boundary
      @expected_revision = expected_revision
    end

    # @spec PARTIAL-CLOSEOUT-065 PARTIAL-CLOSEOUT-066
    def call
      agent_run.with_lock do
        return Result.new(status: :not_waiting, event: nil, reason: nil) unless agent_run.waiting_recovery?
        revision = SourceClosureRecovery.observed_revision(agent_run)
        if !@expected_revision.nil? && @expected_revision != revision.to_s
          return Result.new(status: :not_admitted, event: nil, reason: "operator_recovery_revision_changed")
        end
        admission = SourceClosureRecovery.operator_admission(agent_run:, operator: actor)
        return not_admitted_result(admission) unless admission.allowed?

        job = SourceClosureRecoveryJob.perform_later(agent_run.id, **{ operator_id: actor.id, observed_revision: revision }.compact)
        return Result.new(status: :enqueue_failed, event: nil, reason: nil) unless job && job.successfully_enqueued?

        record_accepted_request(job)
      end
    end

    private

    attr_reader :actor, :agent_run, :boundary

    def not_admitted_result(admission)
      SourceClosureRecovery.record_denial!(agent_run:, reason: admission.reason)
      Result.new(status: :not_admitted, event: nil, reason: admission.reason)
    end

    def record_accepted_request(job)
      event = AccountActivityEvent.transaction(requires_new: true) { record_event(job) }
      Result.new(status: :queued, event:, reason: nil)
    rescue ActiveRecord::ActiveRecordError => error
      Rails.logger.error(message: "source_closure_recovery.audit_record_failed", agent_run_id: agent_run.id,
        actor_id: actor.id, boundary:, error_class: error.class.name, error_message: error.message)
      Result.new(status: :queued_without_audit, event: nil, reason: nil)
    end

    def record_event(job)
      Audit::RecordEvent.call(action: "agent_run.source_closure_recovery_requested", actor:, subject: agent_run,
        metadata: metadata_for(job))
    end

    def metadata_for(job)
      recovery = agent_run.reconciliation.to_h.fetch(SourceClosureRecovery::KEY, {})
      {
        agent_run_id: agent_run.id,
        project_name: agent_run.project.name,
        branch_name: recovery["branch_name"] || agent_run.branch_name,
        result_commit_sha: agent_run.result_commit_sha,
        source_closure_commit_sha: recovery["commit_sha"] || agent_run.result_commit_sha,
        observed_revision: SourceClosureRecovery.observed_revision(agent_run),
        request_phase: "requested",
        request_boundary: boundary,
        queue_job_id: job.job_id
      }
    end
  end
end
