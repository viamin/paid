# frozen_string_literal: true

class RemoveRedundantAbTestCohortAbTestIdIndex < ActiveRecord::Migration[8.1] # @spec POSTGRESQL-PERSISTENCE-AB-TEST-COHORT-INDEX-001
  disable_ddl_transaction!

  REDUNDANT_INDEX = "index_ab_test_cohorts_on_ab_test_id"
  COVERING_INDEX = "index_ab_test_cohorts_on_ab_test_id_and_issue_id"

  def up
    return unless table_exists?(:ab_test_cohorts)

    indexes = connection.indexes(:ab_test_cohorts)
    redundant = indexes.find { |index| index.name == REDUNDANT_INDEX }
    return unless redundant

    unless ab_test_prefix?(redundant)
      raise ActiveRecord::MigrationError, "AB test cohort index no longer matches the original prefix"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX }
    unless coverer && coverer.valid? && coverer.unique && coverer.where.nil? &&
        coverer.using == :btree && coverer.columns == %w[ab_test_id issue_id]
      raise ActiveRecord::MigrationError, "AB test cohort coverer must be a valid full unique btree index"
    end

    remove_index :ab_test_cohorts, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  def down
    return unless table_exists?(:ab_test_cohorts)

    existing = connection.indexes(:ab_test_cohorts).find { |index| index.name == REDUNDANT_INDEX }
    if existing
      return if existing.valid? && ab_test_prefix?(existing)

      raise ActiveRecord::MigrationError, "AB test cohort index already exists with an unexpected definition"
    end

    add_index :ab_test_cohorts, :ab_test_id, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  private

  def ab_test_prefix?(index)
    index.columns == [ "ab_test_id" ] && !index.unique && index.where.nil? &&
      index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct
  end
end
