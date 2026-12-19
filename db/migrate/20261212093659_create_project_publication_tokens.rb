# frozen_string_literal: true

class CreateProjectPublicationTokens < ActiveRecord::Migration[8.1]
  # @spec POSTGRESQL-PERSISTENCE-001 PROJECT-PUBLICATION-001
  def change
    create_table :project_publication_tokens do |t|
      t.references :account, null: false, foreign_key: { on_delete: :cascade }
      t.references :project, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :created_by, null: true, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :public_id, null: false, comment: "Non-secret identifier safe to show in audit history"
      t.string :token_digest, null: false, comment: "SHA-256 digest of the show-once bearer secret"
      t.string :repository_full_name, null: false, comment: "Repository authority snapshot at issuance"
      t.string :name, null: false
      t.string :scopes, array: true, null: false, default: []
      t.datetime :expires_at
      t.datetime :revoked_at
      t.timestamps
    end

    add_index :project_publication_tokens, :public_id, unique: true
    add_index :project_publication_tokens, :token_digest, unique: true
    add_index :project_publication_tokens, %i[project_id revoked_at]

    reversible do |direction|
      direction.up { enable_row_level_security }
      direction.down { disable_row_level_security }
    end
  end

  private

  def enable_row_level_security
    safety_assured do
      execute <<~SQL
        ALTER TABLE project_publication_tokens ENABLE ROW LEVEL SECURITY;
        ALTER TABLE project_publication_tokens FORCE ROW LEVEL SECURITY;
        CREATE POLICY tenant_isolation ON project_publication_tokens
          AS PERMISSIVE FOR ALL
          USING (paid_tenant_bypass() OR (#{tenant_condition}))
          WITH CHECK (paid_tenant_bypass() OR (#{tenant_condition}));
      SQL
    end
  end

  def disable_row_level_security
    safety_assured do
      execute "DROP POLICY IF EXISTS tenant_isolation ON project_publication_tokens"
      execute "ALTER TABLE project_publication_tokens NO FORCE ROW LEVEL SECURITY"
      execute "ALTER TABLE project_publication_tokens DISABLE ROW LEVEL SECURITY"
    end
  end

  def tenant_condition
    <<~SQL.squish
      project_publication_tokens.account_id = paid_current_account_id()
      AND EXISTS (
        SELECT 1 FROM projects
        WHERE projects.id = project_publication_tokens.project_id
          AND projects.account_id = paid_current_account_id()
      )
      AND (
        project_publication_tokens.created_by_id IS NULL
        OR EXISTS (
          SELECT 1 FROM users
          WHERE users.id = project_publication_tokens.created_by_id
            AND users.account_id = paid_current_account_id()
        )
      )
    SQL
  end
end
