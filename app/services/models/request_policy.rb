# frozen_string_literal: true

module Models
  # @spec MODEL-SELECTION-006, MODEL-SELECTION-007
  class RequestPolicy
    RESERVED_FAMILIES = %w[astra fable].freeze

    def self.call(...) = new(...).call

    def initialize(project:, model_id:, explicit:)
      @project = project
      @model_id = model_id.to_s.strip
      @explicit = explicit
    end

    def call
      model = catalog_model
      return Result.new(error: "Unknown model request '#{model_id}'") unless model
      return Result.new(error: "Model '#{model.model_id}' is inactive") unless model.active?
      return Result.new(error: "Model '#{model.model_id}' is blocked by project provider policy") if project.llm_provider_blocked?(model.provider)
      return Result.new(error: "Model '#{model.model_id}' is excluded by project policy") if Array(project.model_preferences["excluded_model_ids"]).include?(model.model_id)
      return Result.new(error: "Model '#{model.model_id}' requires an explicit per-run request") if reserved?(model) && !explicit

      Result.new(model: model)
    end

    private

    attr_reader :project, :model_id, :explicit

    def catalog_model
      provider, bare_id = model_id.split("/", 2)
      return LlmModel.find_by(model_id: model_id) unless bare_id && provider.present?

      LlmModel.find_by(model_id: bare_id, provider: provider)
    end

    def reserved?(model)
      RESERVED_FAMILIES.any? { |family| model.model_id.downcase.include?(family) || model.display_name.downcase.include?(family) }
    end

    Result = Data.define(:model, :error) do
      def success? = error.blank?
    end
  end
end
