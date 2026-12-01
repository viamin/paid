# frozen_string_literal: true

# idx_review_dependency_build_identity covers the removed index's leading column.
# @spec POSTGRESQL-PERSISTENCE-030
class RemoveRedundantReviewDependencyBuildProjectIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = "index_review_dependency_builds_on_project_id"
  COVERING_INDEX_NAME = "idx_review_dependency_build_identity"

  def up
    indexes = connection.indexes(:review_dependency_builds)
    original = indexes.find { |index| index.name == INDEX_NAME }
    return unless original

    unless original.valid? && original.columns == [ "project_id" ] && original.include.blank? && !original.unique &&
        original.where.nil? && original.using == :btree
      raise ActiveRecord::MigrationError, "Review dependency build project index no longer matches the valid nonunique btree prefix"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX_NAME }
    unless coverer && coverer.valid? && coverer.unique && coverer.where.nil? && coverer.using == :btree &&
        coverer.columns == %w[project_id dependency_key]
      raise ActiveRecord::MigrationError, "Review dependency build identity coverer must be a valid full unique btree index"
    end

    remove_index :review_dependency_builds, name: INDEX_NAME, algorithm: :concurrently
  end

  def down
    add_index :review_dependency_builds, :project_id, name: INDEX_NAME,
      algorithm: :concurrently, if_not_exists: true
  end
end
