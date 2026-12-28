# frozen_string_literal: true

# index_llm_model_prices_on_model_route_observed_at covers the removed index's leading column.
# @spec POSTGRESQL-PERSISTENCE-022
class RemoveRedundantLlmModelPricesLlmModelIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  REDUNDANT_INDEX = "index_llm_model_prices_on_llm_model_id"
  COVERING_INDEX = "index_llm_model_prices_on_model_route_observed_at"

  def up
    indexes = connection.indexes(:llm_model_prices)
    redundant = indexes.find { |index| index.name == REDUNDANT_INDEX }
    return unless redundant

    unless original_prefix?(redundant)
      raise ActiveRecord::MigrationError, "Llm model price index no longer matches the original prefix"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX }
    unless coverer && coverer.valid? && !coverer.unique && coverer.where.nil? &&
        coverer.using == :btree && coverer.columns == %w[llm_model_id route observed_at]
      raise ActiveRecord::MigrationError, "Llm model price coverer must be a valid full nonunique btree index"
    end

    remove_index :llm_model_prices, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  def down
    existing = connection.indexes(:llm_model_prices).find { |index| index.name == REDUNDANT_INDEX }
    if existing
      return if existing.valid? && original_prefix?(existing)

      raise ActiveRecord::MigrationError, "Llm model price index already exists with an unexpected definition"
    end

    add_index :llm_model_prices, :llm_model_id, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  private

  def original_prefix?(index)
    index.columns == [ "llm_model_id" ] && !index.unique && index.where.nil? &&
      index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct
  end
end
