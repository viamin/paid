# frozen_string_literal: true

# Removes the redundant single-column project_id index: the unique
# idx_project_mcp_servers_unique on (project_id, mcp_server_definition_id)
# covers the same project_id access path with its leading column (#5790).
class RemoveProjectMcpServersProjectIdIndex < ActiveRecord::Migration[8.1] # @spec POSTGRESQL-PERSISTENCE-PROJECT-MCP-SERVER-INDEX-001
  disable_ddl_transaction!

  INDEX_NAME = "index_project_mcp_servers_on_project_id"
  COVERING_INDEX_NAME = "idx_project_mcp_servers_unique"

  def up
    indexes = connection.indexes(:project_mcp_servers)
    original = indexes.find { |index| index.name == INDEX_NAME }
    return unless original

    unless project_prefix?(original)
      raise ActiveRecord::MigrationError, "Project MCP project index no longer matches the original prefix"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX_NAME }
    unless coverer && coverer.valid? && coverer.unique && coverer.where.nil? &&
        coverer.using == :btree && coverer.columns == %w[project_id mcp_server_definition_id]
      raise ActiveRecord::MigrationError, "Project MCP coverer must be a valid full unique btree index"
    end

    remove_index :project_mcp_servers, name: INDEX_NAME, algorithm: :concurrently
  end

  def down
    existing = connection.indexes(:project_mcp_servers).find { |index| index.name == INDEX_NAME }
    if existing
      return if existing.valid? && project_prefix?(existing)

      raise ActiveRecord::MigrationError, "Project MCP project index already exists with an unexpected definition"
    end

    add_index :project_mcp_servers, :project_id, name: INDEX_NAME, algorithm: :concurrently
  end

  private

  def project_prefix?(index)
    index.columns == [ "project_id" ] && !index.unique && index.where.nil? &&
      index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct
  end
end
