# frozen_string_literal: true

# @spec MODEL-EVIDENCE-003
class CreateModelBenchmarkResults < ActiveRecord::Migration[8.1]
  def up
    create_table :model_benchmark_results,
      comment: "Comparable coding-benchmark evidence. A percentage on one named benchmark at one version and effort; never interchangeable with LlmModel.capability_score." do |t|
      t.references :llm_model, null: false, foreign_key: { on_delete: :cascade }
      t.string :benchmark_name, null: false, limit: 100, comment: "e.g. Terminal-Bench."
      t.string :benchmark_version, null: false, limit: 40, comment: "e.g. 4.1."
      t.string :source, null: false, limit: 60, comment: "e.g. artificial_analysis."
      t.string :evaluated_model, null: false, limit: 200, comment: "The exact model identifier the benchmark evaluated, as reported by the source."
      t.string :effort, comment: "Reasoning effort the score was measured at, e.g. high or medium. NULL when the benchmark has no effort dimension."
      t.string :test_conditions, comment: "Test conditions the score applies under (harness, scaffolding, attempts)."
      t.decimal :score, precision: 6, scale: 3, null: false, comment: "Percentage on this benchmark."
      t.datetime :evaluated_at, null: false, comment: "When the benchmark evaluation is dated."
      t.references :reviewed_by, foreign_key: { to_table: :users, on_delete: :nullify }, comment: "User who reviewed the imported row."
      t.datetime :reviewed_at, comment: "When the import was reviewed."
      t.timestamps
    end

    add_index :model_benchmark_results,
      "llm_model_id, benchmark_name, evaluated_model, (COALESCE(effort, '')), source, benchmark_version, evaluated_at",
      unique: true, name: "index_model_benchmark_results_evidence_identity"
    add_index :model_benchmark_results, %i[llm_model_id evaluated_at],
      name: "index_model_benchmark_results_on_model_evaluated_at"
    add_check_constraint :model_benchmark_results, "score >= 0 AND score <= 100", name: "model_benchmark_results_score_range"
  end

  def down
    drop_table :model_benchmark_results
  end
end
