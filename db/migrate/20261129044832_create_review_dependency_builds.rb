# frozen_string_literal: true

class CreateReviewDependencyBuilds < ActiveRecord::Migration[8.1]
  def change
    create_table :review_dependency_builds, comment: "Single-attempt isolated review dependency image preparation receipts." do |t|
      t.references :account, null: false, foreign_key: true
      t.references :project, null: false, foreign_key: true
      t.references :user, null: false, foreign_key: true
      t.references :agent_image, foreign_key: true
      t.string :dependency_key, null: false
      t.string :status, null: false, default: "queued"
      t.string :source_revision, null: false
      t.string :base_image, null: false
      t.string :container_host, null: false
      t.string :container_id
      t.jsonb :manifest, null: false, default: {}
      t.jsonb :receipt, null: false, default: {}
      t.datetime :started_at
      t.datetime :completed_at
      t.timestamps
    end
    add_index :review_dependency_builds, [:project_id, :dependency_key], unique: true, name: "idx_review_dependency_build_identity"
    reversible do |dir|
      dir.up do
        safety_assured do
          execute <<~SQL
            ALTER TABLE review_dependency_builds ENABLE ROW LEVEL SECURITY;
            ALTER TABLE review_dependency_builds FORCE ROW LEVEL SECURITY;
            CREATE POLICY tenant_isolation ON review_dependency_builds
              USING (paid_tenant_bypass() OR account_id = paid_current_account_id())
              WITH CHECK (paid_tenant_bypass() OR account_id = paid_current_account_id());
          SQL
        end
      end
    end
  end
end
