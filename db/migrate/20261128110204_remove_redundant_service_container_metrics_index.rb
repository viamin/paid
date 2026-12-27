# frozen_string_literal: true

class RemoveRedundantServiceContainerMetricsIndex < ActiveRecord::Migration[8.1] # @spec POSTGRESQL-PERSISTENCE-SERVICE-METRICS-INDEX-001
  disable_ddl_transaction!

  REDUNDANT_INDEX = "index_service_container_metrics_on_service_container_id"
  COVERING_INDEX = "index_service_container_metrics_on_container_and_recorded"

  def up
    indexes = connection.indexes(:service_container_metrics)
    original = indexes.find { |index| index.name == REDUNDANT_INDEX }
    return unless original

    unless service_container_prefix?(original)
      raise ActiveRecord::MigrationError, "Service metrics container index no longer matches the original prefix"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX }
    unless coverer && coverer.valid? && !coverer.unique && coverer.where.nil? &&
        coverer.using == :btree && coverer.columns == %w[service_container_id recorded_at]
      raise ActiveRecord::MigrationError, "Service metrics coverer must be a valid full nonunique btree index"
    end

    remove_index :service_container_metrics, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  def down
    existing = connection.indexes(:service_container_metrics).find { |index| index.name == REDUNDANT_INDEX }
    if existing
      return if existing.valid? && service_container_prefix?(existing)

      raise ActiveRecord::MigrationError, "Service metrics container index already exists with an unexpected definition"
    end

    add_index :service_container_metrics, :service_container_id, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  private

  def service_container_prefix?(index)
    index.columns == [ "service_container_id" ] && !index.unique && index.where.nil? &&
      index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct
  end
end
