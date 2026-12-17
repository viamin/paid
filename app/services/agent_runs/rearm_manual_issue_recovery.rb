# frozen_string_literal: true

module AgentRuns
  # Reconsiders recovery retries deferred by a scheduler pause.
  # @spec MANUAL-RUN-RETRY-010
  class RearmManualIssueRecovery
    def self.call(...) = new(...).call

    def initialize(projects:, paused_since:)
      @projects = projects
      @paused_since = paused_since
    end

    def call
      policy = ManualIssueCreatePrRetryPolicy.new
      ManualIssueCreatePrRetryPolicy.recovery_candidates(projects, paused_since:).find_each do |agent_run|
        policy.schedule(agent_run)
      end
    end

    private

    attr_reader :projects, :paused_since
  end
end
