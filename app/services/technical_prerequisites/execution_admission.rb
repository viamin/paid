# frozen_string_literal: true

module TechnicalPrerequisites
  # The main scheduler reserves native work and durably hands it to its worker.
  class ExecutionAdmission
    DISPATCH_KEY = "native_queue_dispatch".freeze

    def self.capacity_key(agent_run)
      agent_run.goal == AgentRun::CLOSEOUT_VERIFICATION_GOAL ? "closeout_capacity" : "technical_prerequisite_capacity"
    end

    # @spec PARTIAL-CLOSEOUT-067 STAGED-CLOSEOUT-ADOPTION-019
    def self.wake_queue(agent_run:)
      ProcessRunQueueJob.perform_later if agent_run.native_queue_run? && agent_run.status == "queued"
    end

    # Older claim callers cannot independently admit queued native work.
    def self.call(agent_run:)
      wake_queue(agent_run:)
      false
    end

    def self.dispatch(agent_run:, host:, requested_resources: nil)
      raise ArgumentError, "Not a native queue run" unless agent_run.native_queue_run?

      agent_run.with_lock(requires_new: true) do
        return false unless agent_run.native_queue_run? && agent_run.status == "queued" && agent_run.temporal_workflow_id.nil?

        now = Time.current
        identifier = SecureRandom.uuid
        metadata = agent_run.external_metadata.merge(
          "planned_container_host" => host,
          capacity_key(agent_run) => { "host" => host, "observed_at" => now.utc.iso8601 },
          DISPATCH_KEY => { "id" => identifier, "state" => "queued", "host" => host }
        )
        if requested_resources.present?
          metadata["requested_resources"] = requested_resources.stringify_keys.merge(
            "workload_requested" => Capacity::RequestedResources.workload_requested?(
              agent_run.external_metadata["requested_resources"]
            )
          )
        end
        agent_run.update!(status: "running", started_at: nil, provisioning_started_at: now,
          container_host: nil, external_metadata: metadata)
        job_class = agent_run.technical_prerequisite_validation_goal? ? TechnicalPrerequisiteValidationJob : CloseoutVerificationJob
        raise ActiveJob::EnqueueError, "Native execution handoff was refused" unless job_class.perform_later(agent_run.id, identifier)
      end
      true
    end

    def self.claimable?(agent_run:, dispatch_id:)
      dispatch = agent_run.external_metadata[DISPATCH_KEY].to_h
      agent_run.native_queue_run? && agent_run.status == "running" && dispatch_id.present? &&
        dispatch["id"] == dispatch_id && dispatch["state"] == "queued"
    end

    # Called under the execution job's row lock, after its authority recheck.
    def self.claim(agent_run:, dispatch_id:)
      return false unless claimable?(agent_run:, dispatch_id:)

      dispatch = agent_run.external_metadata.fetch(DISPATCH_KEY).merge("state" => "executing")
      agent_run.update!(started_at: Time.current,
        external_metadata: agent_run.external_metadata.merge(DISPATCH_KEY => dispatch))
      true
    end

    def self.defer(agent_run:, dispatch_id:, reason:)
      return unless claimable?(agent_run:, dispatch_id:)

      metadata = agent_run.external_metadata.except(DISPATCH_KEY, "planned_container_host")
      metadata[capacity_key(agent_run)] = { "reason" => reason, "observed_at" => Time.current.utc.iso8601 }
      agent_run.update!(status: "queued", started_at: nil, provisioning_started_at: nil,
        container_host: nil, external_metadata: metadata)
    end

    # A lost delivery must release its reservation without renewing execution authority.
    # @spec PARTIAL-CLOSEOUT-067
    def self.recover_stale_dispatch(agent_run:, before:)
      agent_run.with_lock do
        identifier = agent_run.external_metadata.dig(DISPATCH_KEY, "id")
        return :skip unless claimable?(agent_run:, dispatch_id: identifier) && agent_run.started_at.nil? &&
          agent_run.temporal_workflow_id.nil? && agent_run.provisioning_started_at.present? &&
          agent_run.provisioning_started_at < before &&
          agent_run.container_id.blank? && agent_run.service_container_ids.blank? && agent_run.service_environment.blank?

        if agent_run.stale_requeue_count >= AgentRun::MAX_STALE_REQUEUES
          metadata = agent_run.external_metadata.except(DISPATCH_KEY, "planned_container_host", capacity_key(agent_run))
          agent_run.update!(status: "timeout", completed_at: Time.current, provisioning_started_at: nil,
            container_host: nil, external_metadata: metadata,
            error_message: "#{AgentRun::STALE_DETECTOR_ERROR_PREFIX}: native dispatch retry limit reached")
          agent_run.log!("system", "Unstarted native dispatch exhausted its stale requeue budget")
          return :exhausted
        end

        defer(agent_run:, dispatch_id: identifier, reason: "unstarted native dispatch expired")
        agent_run.update!(stale_requeue_count: agent_run.stale_requeue_count + 1, stale_skip_count: 0)
        agent_run.log!("system", "Unstarted native dispatch released by stale run detector")
        :requeued
      end
    end

    def self.record_deferral(agent_run:, reason:, host: nil)
      agent_run.with_lock do
        return unless agent_run.status == "queued"

        observation = { "reason" => reason, "host" => host, "observed_at" => Time.current.utc.iso8601 }.compact
        agent_run.update!(external_metadata: agent_run.external_metadata.merge(capacity_key(agent_run) => observation))
      end
    end
  end
end
