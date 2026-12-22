# frozen_string_literal: true

# @spec POSTGRESQL-PERSISTENCE-042
class RemoveRedundantRemediationAccountIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = "index_remediation_decisions_on_account_id"
  COVERING_INDEX_NAME = "idx_remediation_decisions_budget_lookup"

  def up
    indexes = connection.indexes(:remediation_decisions)
    original = indexes.find { |index| index.name == INDEX_NAME }
    return unless original

    unless account_prefix?(original)
      raise ActiveRecord::MigrationError, "Remediation account index no longer matches the nonunique prefix"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX_NAME }
    unless coverer && coverer.valid? && coverer.where.nil? && coverer.using == :btree &&
        coverer.columns == %w[account_id diagnosis_attempted_on]
      raise ActiveRecord::MigrationError, "Remediation budget coverer must be a valid full btree index"
    end

    remove_index :remediation_decisions, name: INDEX_NAME, algorithm: :concurrently
  end

  def down
    existing = connection.indexes(:remediation_decisions).find { |index| index.name == INDEX_NAME }
    if existing
      return if account_prefix?(existing)

      raise ActiveRecord::MigrationError, "Remediation account index already exists with an unexpected definition"
    end

    add_index :remediation_decisions, :account_id, name: INDEX_NAME, algorithm: :concurrently
  end

  private

  def account_prefix?(index)
    index.columns == [ "account_id" ] && !index.unique && index.where.nil? &&
      index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct
  end
end
