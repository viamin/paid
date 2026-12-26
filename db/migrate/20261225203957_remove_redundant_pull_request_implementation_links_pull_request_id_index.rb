# frozen_string_literal: true

# index_pr_implementation_links_on_pr_and_issue covers the removed index's leading column.
# @spec POSTGRESQL-PERSISTENCE-PR-IMPLEMENTATION-LINK-INDEX-001
class RemoveRedundantPullRequestImplementationLinksPullRequestIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  REDUNDANT_INDEX = "index_pull_request_implementation_links_on_pull_request_id"
  COVERING_INDEX = "index_pr_implementation_links_on_pr_and_issue"

  def up
    return unless table_exists?(:pull_request_implementation_links)

    indexes = connection.indexes(:pull_request_implementation_links)
    redundant = indexes.find { |index| index.name == REDUNDANT_INDEX }
    return unless redundant

    unless original_prefix?(redundant)
      raise ActiveRecord::MigrationError, "Pull request implementation link index no longer matches the original prefix"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX }
    unless coverer && coverer.valid? && coverer.unique && coverer.where.nil? &&
        coverer.using == :btree && coverer.columns == %w[pull_request_id issue_id]
      raise ActiveRecord::MigrationError, "Pull request implementation link coverer must be a valid full unique btree index"
    end

    remove_index :pull_request_implementation_links, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  def down
    return unless table_exists?(:pull_request_implementation_links)

    existing = connection.indexes(:pull_request_implementation_links).find { |index| index.name == REDUNDANT_INDEX }
    if existing
      return if existing.valid? && original_prefix?(existing)

      raise ActiveRecord::MigrationError, "Pull request implementation link index already exists with an unexpected definition"
    end

    add_index :pull_request_implementation_links, :pull_request_id, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  private

  def original_prefix?(index)
    index.columns == [ "pull_request_id" ] && !index.unique && index.where.nil? &&
      index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct
  end
end
