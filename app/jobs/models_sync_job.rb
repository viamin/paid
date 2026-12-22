# frozen_string_literal: true

class ModelsSyncJob < ApplicationJob
queue_as :within_1_hour

  # @spec MODEL-AVAILABILITY-004 MODEL-AVAILABILITY-008
  def perform
    registry_models = Models::RegistryModels.fetch

    synced, checked = Models::CatalogSnapshot.refresh do
      [ Models::SeedKnownModels.call(registry_models:), Models::ReconcileAvailability.refresh_known_contexts! ]
    end

    Rails.logger.info(
      message: "model_registry.availability_refreshed",
      models_synced: synced,
      models_checked: checked.values.sum,
      contexts: checked
    )
  end
end
