# frozen_string_literal: true

module ConflictRepairs
  # Reuses the manual assessor with automatic authority and admitted-range fences.
  # @spec AUTO-MERGE-015
  class AutomaticScopeReassessment < ReassessScope
    SCOPE_RECOVERY_PROTOCOL = 4
    BaseChanged = Data.define(:base_sha)

    private

    def requesting_actor_authorized?
      super && AutomaticScopeRecovery.allowed?(agent_run, requested_by) && admitted_range_current?
    end

    def admitted_range_current?
      request = agent_run.reload.external_metadata[AutomaticScopeRecovery::METADATA_KEY]
      return false unless request.is_a?(Hash) && request["status"] == "running" && request["requested_by_id"] == requested_by.id
      return false unless request["head_sha"] == agent_run.result_commit_sha

      # The reserved failure range may precede the base fenced by assess.
      evidence_base = request.dig("delivery_recovery", "base_sha") || request["base_sha"]
      AutomaticScopeRecovery.unavailable?(agent_run, request["head_sha"], evidence_base)
    end

    def assess(refs)
      request = agent_run.external_metadata.fetch(AutomaticScopeRecovery::METADATA_KEY)
      return refused("admitted_range_changed") unless refs[:head] == request["head_sha"]
      return BaseChanged.new(refs[:base]) unless refs[:base] == request["base_sha"]

      super
    end

    def changed_range_result(refs, current, decision)
      stale = super
      return stale if current[:head] != refs[:head] || decision.status == "rejected"

      BaseChanged.new(current[:base])
    end

    def lock_requester_authorization!
      requester = super
      project.lock!
      issue.lock!
      project.account.lock!
      project.account.tenant_setting&.lock!
      raise RequestingActorUnauthorized unless requesting_actor_authorized?

      requester
    end
  end
end
