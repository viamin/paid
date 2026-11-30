# frozen_string_literal: true

# Removes the redundant single-column project_id index: the unique
# idx_project_mcp_servers_unique on (project_id, mcp_server_definition_id)
# covers the same project_id access path with its leading column (#5790).
class RemoveProjectMcpServersProjectIdIndex < ActiveRecord::Migration[8.1] # @spec POSTGRESQL-PERSISTENCE-PROJECT-MCP-SERVER-INDEX-001
  disable_ddl_transaction!

  INDEX_NAME = "index_project_mcp_servers_on_project_id"
  COVERING_INDEX_NAME = "idx_project_mcp_servers_unique"

  def up
    return unless covering_index_exists?
    return unless index_exists?(:project_mcp_servers, :project_id, name: INDEX_NAME)

    remove_index :project_mcp_servers, name: INDEX_NAME, algorithm: :concurrently
  end

  def down
    return if index_exists?(:project_mcp_servers, :project_id, name: INDEX_NAME)

    add_index :project_mcp_servers, :project_id, name: INDEX_NAME, algorithm: :concurrently
  end

  private

  def covering_index_exists?
    connection.indexes(:project_mcp_servers).any? do |index|
      index.name == COVERING_INDEX_NAME &&
        index.columns == %w[project_id mcp_server_definition_id] &&
        index.unique && index.valid? && index.where.nil?
    end
  end
end
