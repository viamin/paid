# frozen_string_literal: true

class CreatePullRequestImplementationLinks < ActiveRecord::Migration[8.1]
  def up
    create_table :pull_request_implementation_links do |t|
      t.references :pull_request, null: false, foreign_key: { to_table: :issues }
      t.references :issue, null: false, foreign_key: true
      t.string :evidence, null: false

      t.timestamps
    end

    add_index :pull_request_implementation_links, [ :pull_request_id, :issue_id ], unique: true,
      name: "index_pr_implementation_links_on_pr_and_issue"

    enable_tenant_rls
  end

  def down
    drop_table :pull_request_implementation_links
  end

  def enable_tenant_rls
    # @spec POSTGRESQL-PERSISTENCE-031
    safety_assured do
      execute "ALTER TABLE pull_request_implementation_links ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE pull_request_implementation_links FORCE ROW LEVEL SECURITY"
      execute <<~SQL
        CREATE POLICY tenant_isolation ON pull_request_implementation_links
        AS PERMISSIVE
        FOR ALL
        USING (paid_tenant_bypass() OR #{tenant_scope_valid(
          "pull_request_implementation_links.pull_request_id",
          "pull_request_implementation_links.issue_id"
        )})
        WITH CHECK (paid_tenant_bypass() OR #{tenant_scope_valid(
          "pull_request_implementation_links.pull_request_id",
          "pull_request_implementation_links.issue_id"
        )})
      SQL
    end
  end

  def disable_tenant_rls
    safety_assured do
      execute "DROP POLICY IF EXISTS tenant_isolation ON pull_request_implementation_links"
      execute "ALTER TABLE pull_request_implementation_links NO FORCE ROW LEVEL SECURITY"
      execute "ALTER TABLE pull_request_implementation_links DISABLE ROW LEVEL SECURITY"
    end
  end

  private

  def tenant_scope_valid(pull_request_id, issue_id)
    <<~SQL.squish
      EXISTS (
        SELECT 1
        FROM issues pull_requests
        INNER JOIN issues source_issues
          ON source_issues.id = #{issue_id}
         AND source_issues.project_id = pull_requests.project_id
        INNER JOIN projects
          ON projects.id = pull_requests.project_id
        WHERE pull_requests.id = #{pull_request_id}
          AND projects.account_id = paid_current_account_id()
      )
    SQL
  end
end
