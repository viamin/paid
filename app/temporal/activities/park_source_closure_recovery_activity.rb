# frozen_string_literal: true

module Activities
  class ParkSourceClosureRecoveryActivity < BaseActivity
    activity_name "ParkSourceClosureRecovery"

    def execute(input) # @spec PARTIAL-CLOSEOUT-044 PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-061 PARTIAL-CLOSEOUT-073
      agent_run = AgentRun.find(input.fetch(:agent_run_id))
      PartialCloseouts::SourceClosureRecovery.park!(agent_run: agent_run,
        category: input.fetch(:category), attempts: input.fetch(:attempts, 3), auto_retry: input[:auto_retry] != false,
        revision_observation: input[:revision_observation])
      retry_at = agent_run.reload.reconciliation.dig(PartialCloseouts::SourceClosureRecovery::KEY, "next_retry_at")
      enqueue_retry(agent_run, retry_at) if input[:auto_retry] != false && retry_at.present?
      { agent_run_id: agent_run.id, waiting: true }
    end

    private

    def enqueue_retry(agent_run, retry_at)
      SourceClosureRecoveryJob.set(wait: PartialCloseouts::SourceClosureRecovery::RETRY_DELAY)
        .perform_later(agent_run.id, expected_retry_at: retry_at)
    end
  end
end
