# frozen_string_literal: true

# @spec MODEL-EVIDENCE-005
class CreateLlmModelAliases < ActiveRecord::Migration[8.1]
  def up
    create_table :llm_model_aliases,
      comment: "Dated alias-to-target mappings. An alias resolves to the target effective at a given as-of time, so historical resolutions stay reproducible." do |t|
      t.string :alias_name, null: false, limit: 200
      t.references :llm_model, null: false, foreign_key: { on_delete: :cascade }
      t.string :source, null: false, limit: 40
      t.datetime :effective_from, null: false, comment: "When this alias started pointing at this target."
      t.datetime :effective_to, comment: "When this mapping stopped applying. NULL means open-ended."
      t.timestamps
    end

    add_index :llm_model_aliases, %i[alias_name effective_from],
      unique: true, name: "index_llm_model_aliases_on_alias_and_effective_from"
    add_check_constraint :llm_model_aliases, "effective_to IS NULL OR effective_to > effective_from", name: "llm_model_aliases_effective_window"
  end

  def down
    drop_table :llm_model_aliases
  end
end
