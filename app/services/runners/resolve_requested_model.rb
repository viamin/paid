# frozen_string_literal: true

module Runners
  # @spec MODEL-SELECTION-006, MODEL-SELECTION-007
  class ResolveRequestedModel
    def self.call(...) = new(...).call

    def initialize(runner:, project:, model_id:)
      @runner = runner
      @project = project
      @model_id = model_id
    end

    def call
      request = Models::RequestPolicy.call(project: project, model_id: model_id, explicit: true)
      return failure(request.error, :policy) unless request.success?
      if runner.free_model_policy? && !request.model.free?
        error = "Model '#{request.model.model_id}' is not a free-pricing model; runner '#{runner.runner_key}' is free-model-policy"
        return failure(error, :policy)
      end

      compatibility = ModelCompatibility.call(runner_key: runner.runner_key, model_id: request.model.model_id, auth_type: runner.auth_type)
      return failure(compatibility.reason || "Requested model is incompatible with this runner", :incompatible) if compatibility.unsupported?

      ResolveTierModel::Result.new(model_id: request.model.model_id, source: "explicit_request")
    end

    private

    attr_reader :runner, :project, :model_id

    def failure(error, error_type)
      ResolveTierModel::Result.new(error: error, error_type: error_type)
    end
  end
end
