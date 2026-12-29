# frozen_string_literal: true

# index_model_benchmark_results_on_model_evaluated_at keeps the removed index's
# leading key, and the unique evidence-identity index keeps the benchmark
# identity guarantee, so the single-column llm_model_id prefix is redundant.
# @spec POSTGRESQL-PERSISTENCE-MODEL-BENCHMARK-INDEX-001
class RemoveRedundantModelBenchmarkResultsLlmModelIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  REDUNDANT_INDEX = "index_model_benchmark_results_on_llm_model_id"
  COVERING_INDEX = "index_model_benchmark_results_on_model_evaluated_at"
  EVIDENCE_IDENTITY_INDEX = "index_model_benchmark_results_evidence_identity"

  def up
    return unless table_exists?(:model_benchmark_results)

    indexes = connection.indexes(:model_benchmark_results)
    redundant = indexes.find { |index| index.name == REDUNDANT_INDEX }
    return unless redundant

    unless original_prefix?(redundant)
      raise ActiveRecord::MigrationError, "Model benchmark result index no longer matches the original prefix"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX }
    unless coverer && coverer.valid? && !coverer.unique && coverer.where.nil? &&
        coverer.using == :btree && coverer.columns == %w[llm_model_id evaluated_at]
      raise ActiveRecord::MigrationError, "Model benchmark result coverer must be a valid full nonunique btree index"
    end

    identity = indexes.find { |index| index.name == EVIDENCE_IDENTITY_INDEX }
    unless identity && identity.valid? && identity.unique
      raise ActiveRecord::MigrationError, "Model benchmark result evidence-identity index must stay valid and unique"
    end

    remove_index :model_benchmark_results, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  def down
    return unless table_exists?(:model_benchmark_results)

    existing = connection.indexes(:model_benchmark_results).find { |index| index.name == REDUNDANT_INDEX }
    if existing
      return if existing.valid? && original_prefix?(existing)

      raise ActiveRecord::MigrationError, "Model benchmark result index already exists with an unexpected definition"
    end

    add_index :model_benchmark_results, :llm_model_id, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  private

  def original_prefix?(index)
    index.columns == [ "llm_model_id" ] && !index.unique && index.where.nil? &&
      index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct
  end
end
