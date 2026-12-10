# frozen_string_literal: true

class RemoveRedundantProjectsAccountIdIndex < ActiveRecord::Migration[8.1] # @spec POSTGRESQL-PERSISTENCE-PROJECT-ACCOUNT-INDEX-001
  disable_ddl_transaction!

  UNNEEDED_INDEX_NAME = "index_projects_on_account_id"
  COVERING_INDEX_NAME = "index_projects_on_account_id_and_active"

  def up
    indexes = connection.indexes(:projects)
    original = indexes.find { |index| index.name == UNNEEDED_INDEX_NAME }
    return unless original

    unless account_prefix?(original)
      raise "Refusing to remove #{UNNEEDED_INDEX_NAME}: target definition changed"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX_NAME }
    unless coverer && coverer.valid? && !coverer.unique && coverer.where.nil? &&
        coverer.using == :btree && coverer.columns == %w[account_id active]
      raise "Refusing to remove #{UNNEEDED_INDEX_NAME}: coverer #{COVERING_INDEX_NAME} must be a valid full nonunique btree index"
    end

    remove_index :projects, name: UNNEEDED_INDEX_NAME, algorithm: :concurrently
  end

  def down
    existing = connection.indexes(:projects).find { |index| index.name == UNNEEDED_INDEX_NAME }
    if existing
      return if existing.valid? && account_prefix?(existing)

      raise "Refusing to restore #{UNNEEDED_INDEX_NAME}: existing definition is incompatible or invalid"
    end

    add_index :projects, :account_id, name: UNNEEDED_INDEX_NAME, algorithm: :concurrently
  end

  private

  def account_prefix?(index)
    index.columns == [ "account_id" ] && !index.unique && index.where.nil? &&
      index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct
  end
end
