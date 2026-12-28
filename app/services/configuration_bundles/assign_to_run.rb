# frozen_string_literal: true

require "digest"

module ConfigurationBundles
  class AssignToRun
    include BundleFingerprinting

    INVALID_EXPERIMENT_VALUE = Object.new
    FingerprintMismatchError = Class.new(StandardError)
    OPTIONAL_EMPTY_DEFINITION_KEYS = %w[
      custom_prompt_sha256
      model_selection
      mcp_servers
      marketplace_entries
      service_container_ids
    ].freeze

    attr_reader :agent_run

    def initialize(agent_run:)
      @agent_run = agent_run
    end

    def self.call(...)
      new(...).call
    end

    def call
      return preserve_existing_bundle if preserve_existing_bundle?

      selection = optimizer_selection
      definition, fingerprint = selected_bundle_payload(selection)
      log_selection_fingerprint_mismatch(selection:, fingerprint:) if selection

      bundle = find_or_create_bundle(fingerprint:, definition:)
      agent_run.update!(
        configuration_bundle: bundle,
        configuration_bundle_selection_mode: selection&.selection_mode,
        configuration_bundle_selection_context: selection&.selection_context
      )
      bundle
    end

    private

    def find_or_create_bundle(fingerprint:, definition:)
      existing_bundle = bundle_scope.find_by(fingerprint: fingerprint)
      return existing_bundle if matching_bundle_definition?(existing_bundle, definition)
      raise_fingerprint_mismatch! if existing_bundle

      account.with_lock do
        locked_bundle = bundle_scope.find_by(fingerprint: fingerprint)
        return locked_bundle if matching_bundle_definition?(locked_bundle, definition)
        raise_fingerprint_mismatch! if locked_bundle

        create_runtime_bundle(fingerprint:, definition:)
      end
    rescue ActiveRecord::RecordNotUnique
      retried_bundle = bundle_scope.find_by!(fingerprint: fingerprint)
      return retried_bundle if matching_bundle_definition?(retried_bundle, definition)

      raise_fingerprint_mismatch!
    end

    def create_runtime_bundle(fingerprint:, definition:)
      ConfigurationBundle.create!(
        account: account,
        project: runtime_project,
        prompt_version: agent_run.prompt_version,
        name: "Runtime Bundle #{fingerprint.first(12)}",
        version: next_runtime_bundle_version,
        status: "active",
        strategy: "runtime_snapshot",
        strategy_params: {},
        context: { "identity" => bundle_identity_metadata(definition) },
        fingerprint: fingerprint,
        definition: definition
      )
    end

    # @spec BUNDLE-OPT-003
    def runtime_project
      agent_run.project if agent_run.prompt_version&.prompt&.project_level?
    end

    def next_runtime_bundle_version
      ConfigurationBundle.where(account: account, project: runtime_project).maximum(:version).to_i + 1
    end

    def bundle_scope
      ConfigurationBundle.where(account: account)
    end

    def account
      agent_run.project.account
    end

    def matching_bundle_definition?(bundle, definition)
      bundle&.definition == definition
    end

    def preserve_existing_bundle?
      current_bundle = agent_run.try(:configuration_bundle)
      current_bundle.present? && existing_bundle_matches_run?(current_bundle)
    end

    def preserve_existing_bundle
      agent_run.try(:configuration_bundle)
    end

    def raise_fingerprint_mismatch!
      raise FingerprintMismatchError, "Configuration bundle fingerprint collision for account #{account.id}"
    end

    def bundle_definition(selected_variants = nil)
      canonicalize(
        {
          schema_version: 2,
          goal: agent_run.goal,
          agent_type: agent_run.agent_type,
          runner_id: agent_run.runner_id,
          prompt_version_id: agent_run.prompt_version_id,
          custom_prompt_sha256: custom_prompt_sha256,
          model_selection: model_selection_definition,
          ordered_runner_set: ordered_runner_set,
          service_container_ids: normalized_service_container_ids,
          mcp_servers: normalized_mcp_servers,
          marketplace_entries: normalized_marketplace_entries,
          experiments: experiment_definitions(selected_variants)
        }.compact
      )
    end

    def existing_bundle_matches_run?(bundle)
      definition = bundle.definition
      return false unless definition.is_a?(Hash)

      normalized_existing_bundle_attributes(definition) == expected_existing_bundle_attributes_for(definition)
    end

    def normalized_marketplace_entries
      return [] unless agent_run.respond_to?(:agent_run_marketplace_entries)

      agent_run.agent_run_marketplace_entries.ordered.map do |attachment|
        rendered_payload = MarketplaceEntries::Renderer.for_attachment(
          attachment,
          provider_key: marketplace_provider_key
        )

        {
          entry_id: attachment.marketplace_entry_id,
          version_id: attachment.marketplace_entry_version_id,
          source: attachment.attachment_source,
          rendered_format: rendered_payload.fetch("provider_format"),
          rendered_payload: rendered_payload
        }
      end
    end

    def marketplace_provider_key
      @marketplace_provider_key ||= agent_run.runner&.runner_key ||
        RunnerSupport.runner_key_for_agent_type(agent_run.agent_type)
    end

    def experiment_definitions(selected_variants = nil)
      ConfigurationExperiment::TRACKED_CONFIG_KEYS.each_with_object({}) do |config_key, definitions|
        experiment = ConfigurationExperiment.active_for(config_key, project: agent_run.project, agent_run: agent_run)
        next unless experiment

        selected_variant = selected_variant_for_experiment(experiment, selected_variants)
        assignment = ConfigurationExperiments::Assign.call(
          configuration_experiment: experiment,
          agent_run: agent_run,
          variant: selected_variant
        )
        parsed_value = parsed_assignment_value(assignment, experiment:)
        next if parsed_value.equal?(INVALID_EXPERIMENT_VALUE)

        definitions[config_key] = {
          configuration_experiment_id: experiment.id,
          configuration_experiment_variant_id: assignment.configuration_experiment_variant_id,
          value: parsed_value
        }
      end
    end

    def selected_variant_for_experiment(experiment, selected_variants)
      existing_assignment = existing_optimizer_assignment_for(experiment)
      return existing_assignment.configuration_experiment_variant if existing_assignment

      selected_variants&.[](experiment.id)
    end

    def parsed_assignment_value(assignment, experiment:)
      assignment.configuration_experiment_variant.parsed_value
    rescue StandardError => e
      assignment.destroy! if assignment.persisted?

      Rails.logger.warn(
        message: "configuration_bundles.invalid_experiment_value_skipped",
        agent_run_id: agent_run.id,
        configuration_experiment_id: experiment.id,
        configuration_experiment_variant_id: assignment.configuration_experiment_variant_id,
        error_class: e.class.name,
        error: e.message
      )

      INVALID_EXPERIMENT_VALUE
    end

    def selected_bundle_payload(selection)
      definition = selection&.definition
      fingerprint = selection&.fingerprint
      computed_fingerprint = bundle_fingerprint(definition) if definition.is_a?(Hash)
      created_assignments = []

      if optimizer_payload_usable?(selection, definition, fingerprint, computed_fingerprint) &&
          optimizer_payload_matches_resolved_assignments?(definition, persist_optimizer_assignments(selection, created_assignments:))
        return [ definition, computed_fingerprint ]
      end

      cleanup_created_optimizer_assignments(created_assignments)
      fallback_definition = rebuild_bundle_definition(selection)
      [ fallback_definition, bundle_fingerprint(fallback_definition) ]
    end

    def rebuild_bundle_definition(selection)
      bundle_definition(normalized_variant_by_experiment_id(selection))
    rescue StandardError => e
      Rails.logger.warn(
        message: "configuration_bundles.optimizer_fallback_rebuild_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message
      )

      bundle_definition
    end

    def persist_optimizer_assignments(selection, created_assignments:)
      optimizer_assignment_inputs(selection).each_with_object({}) do |(experiment, variant), resolved_variants|
        existing_assignment = existing_optimizer_assignment_for(experiment)
        if existing_assignment
          resolved_variants[experiment.id] = existing_assignment.configuration_experiment_variant
          next
        end

        assignment = ConfigurationExperiments::Assign.call(
          configuration_experiment: experiment,
          agent_run: agent_run,
          variant: variant
        )
        created_assignments << assignment if optimizer_assignment_created?(assignment)
        resolved_variants[experiment.id] = assignment.configuration_experiment_variant
      end
    rescue StandardError => e
      cleanup_created_optimizer_assignments(created_assignments)
      Rails.logger.warn(
        message: "configuration_bundles.optimizer_assignment_persistence_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message
      )
      false
    end

    def existing_optimizer_assignment_for(experiment)
      ConfigurationExperimentAssignment.find_by(
        configuration_experiment: experiment,
        agent_run: agent_run
      )
    rescue ActiveRecord::ConnectionNotEstablished
      nil
    end

    def optimizer_assignment_created?(assignment)
      return assignment.previously_new_record? if assignment.respond_to?(:previously_new_record?)
      return assignment.saved_change_to_id? if assignment.respond_to?(:saved_change_to_id?)

      false
    end

    def cleanup_created_optimizer_assignments(assignments)
      assignments.each { |assignment| assignment.destroy! if assignment.respond_to?(:destroy!) }
    rescue StandardError => e
      Rails.logger.warn(
        message: "configuration_bundles.optimizer_assignment_cleanup_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message
      )
    end

    def optimizer_payload_matches_resolved_assignments?(definition, resolved_variants)
      return false if resolved_variants == false

      optimizer_experiments_match_variants?(definition, resolved_variants)
    end

    def optimizer_assignment_inputs(selection)
      variant_by_experiment_id = normalized_variant_by_experiment_id(selection)
      return variant_by_experiment_id.map { |experiment_id, variant| [ optimizer_experiment_for(variant, experiment_id), variant ] } if variant_by_experiment_id.present?

      optimizer_assignment_inputs_from_definition(selection&.definition)
    end

    def normalized_variant_by_experiment_id(selection)
      normalize_variant_by_experiment_id(selection&.variant_by_experiment_id)
    end

    def normalize_variant_by_experiment_id(variant_by_experiment_id)
      return {} unless variant_by_experiment_id.is_a?(Hash)

      variant_by_experiment_id.transform_keys { |experiment_id| Integer(experiment_id, exception: false) || experiment_id }
    end

    def optimizer_assignment_inputs_from_definition(definition)
      definition.fetch("experiments", {}).values.filter_map do |experiment_definition|
        experiment_id = normalize_optimizer_experiment_id(experiment_definition["configuration_experiment_id"])
        variant_id = experiment_definition["configuration_experiment_variant_id"]
        next if experiment_id.blank? || variant_id.blank?

        experiment = active_experiments_by_id[experiment_id]
        raise ActiveRecord::RecordNotFound, "configuration experiment is no longer active" unless experiment

        variant = optimizer_definition_variant_for(experiment, variant_id)
        raise ArgumentError, "configuration experiment variant value must match the optimizer definition" unless optimizer_definition_variant_matches?(experiment_definition, variant, experiment:)

        [ experiment, variant ]
      end
    end

    def optimizer_definition_variant_for(experiment, variant_id)
      variant = ConfigurationExperimentVariant.find_by(id: variant_id, configuration_experiment_id: experiment.id)
      return variant if variant

      raise ActiveRecord::RecordNotFound, "configuration experiment variant is no longer active"
    end

    def optimizer_experiment_for(variant, experiment_id)
      experiment = active_experiments_by_id[experiment_id]
      raise ActiveRecord::RecordNotFound, "configuration experiment is no longer active" unless experiment

      return experiment if optimizer_variant_matches_experiment?(variant, experiment)

      raise ArgumentError, "configuration experiment variant does not belong to the optimizer experiment"
    end

    def optimizer_variant_matches_experiment?(variant, experiment)
      variant_experiment_id =
        if variant.respond_to?(:configuration_experiment_id)
          variant.configuration_experiment_id
        elsif variant.respond_to?(:configuration_experiment)
          variant.configuration_experiment&.id
        end

      variant_experiment_id.nil? || variant_experiment_id == experiment.id
    end

    def normalize_optimizer_experiment_id(experiment_id)
      Integer(experiment_id, exception: false) || experiment_id
    end

    def optimizer_payload_usable?(selection, definition, fingerprint, computed_fingerprint)
      return false unless definition.is_a?(Hash)
      return false unless optimizer_definition_matches_run?(definition)
      return false unless optimizer_definition_experiments_complete?(definition)
      return false unless optimizer_experiments_match_variants?(definition, selection&.variant_by_experiment_id)
      return true if fingerprint.blank?
      return true if fingerprint == computed_fingerprint

      Rails.logger.warn(
        message: "configuration_bundles.optimizer_payload_fingerprint_mismatch",
        agent_run_id: agent_run.id,
        optimizer_fingerprint: fingerprint,
        computed_fingerprint: computed_fingerprint
      )
      false
    rescue StandardError => e
      Rails.logger.warn(
        message: "configuration_bundles.optimizer_payload_validation_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message
      )
      false
    end

    def optimizer_definition_experiments_complete?(definition)
      experiment_definitions = definition.fetch("experiments", {})
      expected_experiments = active_experiments.index_by(&:config_key)
      return true if experiment_definitions.keys.sort == expected_experiments.keys.sort &&
        experiment_definitions.all? { |config_key, experiment_definition| optimizer_experiment_definition_complete?(config_key, experiment_definition, expected_experiments) }

      Rails.logger.warn(
        message: "configuration_bundles.optimizer_payload_incomplete_experiments",
        agent_run_id: agent_run.id
      )
      false
    end

    def optimizer_experiment_definition_complete?(config_key, experiment_definition, expected_experiments)
      experiment = expected_experiments[config_key]
      return false unless experiment_definition.is_a?(Hash)

      normalize_optimizer_experiment_id(experiment_definition["configuration_experiment_id"]) == experiment.id &&
        experiment_definition["configuration_experiment_variant_id"].present?
    end

    def optimizer_experiments_match_variants?(definition, variant_by_experiment_id)
      variant_by_experiment_id = normalize_variant_by_experiment_id(variant_by_experiment_id)
      return true if variant_by_experiment_id.blank?

      expected_experiments = variant_by_experiment_id.each_with_object({}) do |(experiment_id, variant), definitions|
        experiment = optimizer_experiment_for(variant, experiment_id)
        parsed_value = parsed_optimizer_variant_value(variant, experiment:)
        return false if parsed_value.equal?(INVALID_EXPERIMENT_VALUE)

        definitions[experiment.config_key] = {
          "configuration_experiment_id" => experiment.id,
          "configuration_experiment_variant_id" => variant.id,
          "value" => parsed_value
        }
      end

      normalized_definition_experiments = normalize_optimizer_definition_experiments(definition.fetch("experiments", {}))
      return true if normalized_definition_experiments == expected_experiments

      Rails.logger.warn(
        message: "configuration_bundles.optimizer_payload_experiments_mismatch",
        agent_run_id: agent_run.id
      )
      false
    end

    def normalize_optimizer_definition_experiments(experiments)
      return {} unless experiments.is_a?(Hash)

      experiments.to_h do |config_key, experiment_definition|
        normalized_definition =
          if experiment_definition.is_a?(Hash)
            experiment_definition.merge(
              "configuration_experiment_id" => normalize_optimizer_experiment_id(
                experiment_definition["configuration_experiment_id"]
              )
            )
          else
            experiment_definition
          end

        [ config_key, normalized_definition ]
      end
    end

    def optimizer_definition_matches_run?(definition)
      return true if normalized_optimizer_definition_attributes(definition) == expected_optimizer_definition_attributes

      Rails.logger.warn(
        message: "configuration_bundles.optimizer_payload_definition_mismatch",
        agent_run_id: agent_run.id
      )
      false
    end

    def active_experiments
      @active_experiments ||= ConfigurationExperiment::TRACKED_CONFIG_KEYS.filter_map do |config_key|
        ConfigurationExperiment.active_for(config_key, project: agent_run.project, agent_run: agent_run)
      end
    end

    def active_experiments_by_id
      @active_experiments_by_id ||= active_experiments.index_by(&:id)
    end

    def parsed_optimizer_variant_value(variant, experiment:)
      variant.parsed_value
    rescue StandardError => e
      Rails.logger.warn(
        message: "configuration_bundles.invalid_optimizer_variant_skipped",
        agent_run_id: agent_run.id,
        configuration_experiment_id: experiment.id,
        configuration_experiment_variant_id: variant.id,
        error_class: e.class.name,
        error: e.message
      )

      INVALID_EXPERIMENT_VALUE
    end

    def optimizer_definition_variant_matches?(experiment_definition, variant, experiment:)
      expected_value = experiment_definition["value"]
      parsed_value = parsed_optimizer_variant_value(variant, experiment:)
      return false if parsed_value.equal?(INVALID_EXPERIMENT_VALUE)

      expected_value == parsed_value
    end

    def expected_optimizer_definition_attributes
      normalize_optimizer_definition_attributes(
        {
          schema_version: 2,
          goal: agent_run.goal,
          agent_type: agent_run.agent_type,
          provider_id: agent_run.provider_id,
          prompt_version_id: agent_run.prompt_version_id,
          custom_prompt_sha256: custom_prompt_sha256,
          model_selection: model_selection_definition,
          ordered_runner_set: ordered_runner_set,
          service_container_ids: normalized_service_container_ids,
          mcp_servers: normalized_mcp_servers,
          marketplace_entries: normalized_marketplace_entries
        }.compact
      )
    end

    def expected_existing_bundle_attributes_for(definition)
      normalize_existing_bundle_attributes(
        if definition["schema_version"].to_i >= 2
          {
            schema_version: 2,
            goal: agent_run.goal,
            agent_type: agent_run.agent_type,
            runner_id: agent_run.runner_id,
            prompt_version_id: agent_run.prompt_version_id,
            custom_prompt_sha256: custom_prompt_sha256,
            model_selection: model_selection_definition,
            ordered_runner_set: ordered_runner_set,
            service_container_ids: normalized_service_container_ids,
            mcp_servers: normalized_mcp_servers,
            marketplace_entries: normalized_marketplace_entries
          }
        else
          {
            schema_version: 1,
            goal: agent_run.goal,
            agent_type: agent_run.agent_type,
            runner_id: agent_run.runner_id,
            prompt_version_id: agent_run.prompt_version_id,
            custom_prompt_sha256: custom_prompt_sha256,
            model_selection: legacy_model_selection_definition,
            service_container_ids: normalized_service_container_ids,
            mcp_servers: normalized_mcp_servers,
            marketplace_entries: normalized_marketplace_entries
          }
        end.compact
      )
    end

    def normalized_optimizer_definition_attributes(definition)
      normalize_optimizer_definition_attributes(definition.except("experiments"))
    end

    def normalized_existing_bundle_attributes(definition)
      normalize_existing_bundle_attributes(definition.except("experiments"))
    end

    def normalize_optimizer_definition_attributes(definition)
      canonicalize(definition).tap do |attributes|
        attributes.delete_if { |_key, value| value.nil? }
        OPTIONAL_EMPTY_DEFINITION_KEYS.each do |key|
          attributes.delete(key) if attributes[key].blank?
        end
      end
    end

    def normalize_existing_bundle_attributes(definition)
      normalize_optimizer_definition_attributes(definition)
    end

    def legacy_model_selection_definition
      selection = agent_run.model_selection
      llm_model = selection&.llm_model
      return unless selection && llm_model

      canonicalize(
        {
          llm_model_id: llm_model.model_id,
          llm_provider: llm_model.provider,
          tier: selection.tier,
          selector_type: selection.selector_type,
          escalated_from_tier: selection.escalated_from_tier,
          escalated_reason: selection.escalated_reason
        }.compact
      )
    end

    def optimizer_selection
      ConfigurationBundles::Optimizer.call(agent_run: agent_run)
    rescue StandardError => e
      Rails.logger.warn(
        message: "configuration_bundles.optimizer_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message
      )
      nil
    end

    def log_selection_fingerprint_mismatch(selection:, fingerprint:)
      return if selection.fingerprint.blank? || selection.fingerprint == fingerprint

      Rails.logger.warn(
        message: "configuration_bundles.selection_fingerprint_mismatch",
        agent_run_id: agent_run.id,
        optimizer_fingerprint: selection.fingerprint,
        resolved_fingerprint: fingerprint
      )
    end
  end
end
