# frozen_string_literal: true

module PartialCloseouts
  # Reuses action-required notifications as the durable Inbox surface for a parked run.
  # @spec PARTIAL-CLOSEOUT-072 PARTIAL-CLOSEOUT-073 OPERATOR-INBOX-031
  class SourceClosureRecoveryInbox
    SOURCE = "source_closure_recovery_blocked"

    def self.reconcile!(...) = new(...).reconcile!

    def initialize(agent_run:)
      @agent_run = agent_run
    end

    def reconcile!
      return Notifications::Resolve.call(account: account, source: SOURCE, subject: agent_run) unless status.blocked?

      Notifications::Publish.call(account:, source: SOURCE, subject: agent_run, severity: :error, blocking: true,
        nav_section: "agent_runs", title: "Source-closure recovery needs attention for run ##{agent_run.id}",
        action_url: Rails.application.routes.url_helpers.project_agent_run_path(agent_run.project, agent_run),
        description: status.guidance, metadata: metadata)
    end

    private

    attr_reader :agent_run

    def account = agent_run.project.account
    def status = @status ||= SourceClosureRecoveryStatus.for(agent_run:)

    def metadata
      {
        agent_run_id: agent_run.id,
        revision: recovery["commit_sha"] || agent_run.result_commit_sha,
        branch_name: recovery["branch_name"] || agent_run.branch_name,
        failure_category: status.failure_category,
        revision_observation: recovery["revision_observation"],
        stop_reason: status.stop_reason,
        recovery_state: status.state,
        automatic_remaining: status.automatic_remaining,
        operator_remaining: status.operator_remaining,
        recommended_action: status.guidance,
        remediation_steps: [ status.guidance ]
      }.compact
    end

    def recovery = agent_run.reconciliation.to_h.fetch(SourceClosureRecovery::KEY, {})
  end
end
