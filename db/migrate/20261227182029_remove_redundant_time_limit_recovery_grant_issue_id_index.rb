# frozen_string_literal: true

class RemoveRedundantTimeLimitRecoveryGrantIssueIdIndex < ActiveRecord::Migration[8.1] # @spec POSTGRESQL-PERSISTENCE-022
  disable_ddl_transaction!

  REDUNDANT_INDEX = "index_time_limit_recovery_grants_on_issue_id"
  COVERING_INDEX = "index_time_limit_recovery_grants_on_issue_id_and_status"

  def up
    indexes = connection.indexes(:time_limit_recovery_grants)
    redundant = indexes.find { |index| index.name == REDUNDANT_INDEX }
    return unless redundant

    unless original_prefix?(redundant)
      raise ActiveRecord::MigrationError, "Time-limit recovery grant index no longer matches the original prefix"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX }
    unless coverer && coverer.valid? && !coverer.unique && coverer.where.nil? &&
        coverer.using == :btree && coverer.columns == %w[issue_id status]
      raise ActiveRecord::MigrationError, "Time-limit recovery grant coverer must be a valid full nonunique btree index"
    end

    remove_index :time_limit_recovery_grants, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  def down
    existing = connection.indexes(:time_limit_recovery_grants).find { |index| index.name == REDUNDANT_INDEX }
    if existing
      return if existing.valid? && original_prefix?(existing)

      raise ActiveRecord::MigrationError, "Time-limit recovery grant index already exists with an unexpected definition"
    end

    add_index :time_limit_recovery_grants, :issue_id, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  private

  def original_prefix?(index)
    index.columns == [ "issue_id" ] && !index.unique && index.where.nil? &&
      index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct
  end
end
