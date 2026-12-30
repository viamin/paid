# frozen_string_literal: true

module Models
  # @spec MODEL-SELECTION-006, MODEL-SELECTION-007
  class RequestPolicy
    RESERVED_FAMILIES = %w[astra fable].freeze

    def self.call(...) = new(...).call

    def self.stored_request(project:, model_id:)
      request = call(project:, model_id:, explicit: true)
      return request unless request.success? && request.model.model_id != model_id

      Result.new(model: nil, error: "The stored model request no longer identifies its original model")
    end

    def self.reserved?(model)
      return false unless model

      reserved_name?(model.model_id) || reserved_name?(model.display_name)
    end

    def self.reserved_id?(model_id, model: catalog_model(model_id))
      reserved_name?(model_id) || reserved?(model)
    end

    def self.reserved_name?(name)
      RESERVED_FAMILIES.any? { |family| name.to_s.downcase.include?(family) }
    end

    private_class_method :reserved_name?

    def self.without_reserved(scope)
      patterns = RESERVED_FAMILIES.map { |family| "%#{family}%" }
      scope.where.not("LOWER(model_id) LIKE ANY (ARRAY[:patterns]) OR LOWER(display_name) LIKE ANY (ARRAY[:patterns])", patterns: patterns)
    end

    def self.catalog_model(model_id)
      model_id = model_id.to_s.strip
      provider, bare_id = model_id.split("/", 2)
      candidates = [ LlmModel.find_by(model_id: model_id), alias_model(model_id) ]
      if bare_id && provider.present?
        candidates << LlmModel.find_by(model_id: bare_id, provider: provider)
        bare_alias = alias_model(bare_id)
        candidates << bare_alias if bare_alias&.provider == provider
        # OpenRouter catalog IDs are vendor/model slugs. The vendor is part
        # of the ID, while a qualified alias still has to match its provider.
        return if candidates.compact.any? do |model|
          model.provider != provider && !(model.provider == "openrouter" && model.model_id == model_id)
        end
      end
      matches = candidates.compact.uniq
      matches.first if matches.one?
    end

    def self.alias_model(alias_name)
      ModelEvidence::ResolveAlias.call(alias_name: alias_name)&.llm_model
    end

    private_class_method :alias_model

    def initialize(project:, model_id:, explicit:)
      @project = project
      @model_id = model_id.to_s.strip
      @explicit = explicit
    end

    def call
      model = self.class.catalog_model(model_id)
      return Result.new(model: nil, error: "Unknown model request '#{model_id}'") unless model
      return Result.new(model: nil, error: "Model '#{model.model_id}' is inactive") unless model.active?
      return Result.new(model: nil, error: "Model '#{model.model_id}' is blocked by project provider policy") if project.llm_provider_blocked?(model.provider)
      return Result.new(model: nil, error: "Model '#{model.model_id}' is excluded by project policy") if Array(project.model_preferences["excluded_model_ids"]).include?(model.model_id)
      return Result.new(model: nil, error: "Model '#{model.model_id}' violates project required model policy") if violates_required_model?(model)
      return Result.new(model: nil, error: "Model '#{model.model_id}' requires an explicit per-run request") if self.class.reserved?(model) && !explicit

      Result.new(model: model, error: nil)
    end

    private

    attr_reader :project, :model_id, :explicit

    def violates_required_model?(model)
      required_model_id = project.model_preferences["required_model_id"]
      explicit && required_model_id.present? && required_model_id != model.model_id
    end

    Result = Data.define(:model, :error) do
      def success? = error.blank?
    end
  end
end
