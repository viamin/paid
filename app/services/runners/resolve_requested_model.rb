# frozen_string_literal: true

module Runners
  # @spec MODEL-SELECTION-006, MODEL-SELECTION-007
  class ResolveRequestedModel
    def self.call(...) = new(...).call

    def initialize(runner:, project:, model_id:, agent_run: nil)
      @runner = runner
      @project = project
      @model_id = model_id
      @agent_run = agent_run
    end

    def call
      request = Models::RequestPolicy.stored_request(project:, model_id:)
      return failure(request.error, :policy) unless request.success?
      return failure("Requested model requires an enabled connection in this account", :incompatible) unless usable_connection?
      unless VerifiedModels.within_tier_bounds?(request.model, project.model_preferences, agent_run&.goal)
        return failure("Requested model violates project tier limits", :policy)
      end

      evaluation = PolicyControls::Evaluate.call(project:, runner:, model: request.model, goal: agent_run&.goal,
        issue: agent_run&.issue, prompt: agent_run&.custom_prompt, target_branch: project.default_branch,
        service_containers: project.service_containers)
      return failure(evaluation.reason, :policy) unless evaluation.allowed

      if runner.free_model_policy? && !request.model.free?
        error = "Model '#{request.model.model_id}' is not a free-pricing model; runner '#{runner.runner_key}' is free-model-policy"
        return failure(error, :policy)
      end

      compatibility = ModelCompatibility.call(runner_key: runner.runner_key, model_id: request.model.model_id, auth_type: runner.auth_type)
      return failure(compatibility.reason || "Requested model is incompatible with this runner", :incompatible) if compatibility.unsupported?

      ResolveTierModel::Result.new(model_id: request.model.model_id, source: "explicit_request")
    end

    private

    attr_reader :runner, :project, :model_id, :agent_run

    def usable_connection?
      return false unless runner&.persisted? && !runner.discarded? && runner.enabled_for_agent_runs?
      return false unless runner.user.account_id == project.account_id && runner.execution_enabled_for_agent_runs?
      return runner.provider_api_key&.user&.account_id == project.account_id if runner.api_key?
      return runner.active_integration_credential? && runner.integration_credential.account_id == project.account_id if runner.integration_credential

      true
    end

    def failure(error, error_type)
      ResolveTierModel::Result.new(error: error, error_type: error_type)
    end
  end
end
