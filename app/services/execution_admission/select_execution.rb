# frozen_string_literal: true

module ExecutionAdmission
  # Agent-only order stays with the existing scheduler; mixed heads share age
  # and priority rather than assigning a privileged rank to a workload type.
  # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-009
  class SelectExecution
    Candidate = Data.define(:record, :account_id, :project_count, :user_count, :priority, :queued_at, :identity, :mode)

    def self.call(agent_heads:, image_requests:)
      new.call(agent_heads: agent_heads, image_requests: image_requests)
    end

    def call(agent_heads:, image_requests:)
      candidates = agent_heads.map { |run| agent_candidate(run) } + image_requests.map { |request| image_candidate(request) }
      heads = candidates.group_by(&:account_id).values.map do |account_candidates|
        account_candidates.min_by { |entry| account_key(entry) }
      end
      heads.min_by { |entry| global_key(entry) }&.record
    end

    private

    def agent_candidate(run)
      Candidate.new(record: run, account_id: run.project.account_id,
        project_count: run.attributes.fetch("project_active_count", 0).to_i,
        user_count: run.attributes.fetch("user_active_count", 0).to_i,
        priority: run.attributes.fetch("queue_priority").to_i, queued_at: run.created_at,
        identity: "agent_run:#{run.id}", mode: fairness_mode(run.project))
    end

    def image_candidate(request)
      project_count = AgentRun.active_count_for_project(request.project) + ReviewDependencyBuild.active_count(project_id: request.project_id)
      user_count = if request.user
        AgentRun.active_count_for_user(request.user) + ReviewDependencyBuild.active_count(user_id: request.user_id)
      else
        0
      end
      Candidate.new(record: request, account_id: request.account_id,
        project_count: project_count, user_count: user_count, priority: request.priority,
        queued_at: request.requested_at, identity: "review_dependency_image:#{request.id}", mode: fairness_mode(request.project))
    end

    def fairness_mode(project)
      project.account.tenant_setting&.queue_fairness_mode || TenantSetting::DEFAULT_QUEUE_FAIRNESS_MODE
    end

    def account_key(entry)
      order = [ entry.priority, entry.queued_at, entry.identity ]
      entry.mode == "fair_share" ? [ entry.project_count, entry.user_count, *order ] : order
    end

    def global_key(entry)
      [ entry.project_count, entry.user_count, entry.priority, entry.queued_at, entry.identity ]
    end
  end
end
