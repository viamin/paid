# frozen_string_literal: true

class CreateProjectPublicationTokens < ActiveRecord::Migration[8.1]
  def change
    create_table :project_publication_tokens do |t|
      t.references :account, null: false, foreign_key: true
      t.references :project, null: false, foreign_key: true
      t.references :created_by, null: false, foreign_key: { to_table: :users }
      t.string :public_id, null: false, comment: "Non-secret identifier safe to show in audit history"
      t.string :token_digest, null: false, comment: "SHA-256 digest of the show-once bearer secret"
      t.string :repository_full_name, null: false, comment: "Repository authority snapshot at issuance"
      t.string :name, null: false
      t.string :scopes, array: true, null: false, default: []
      t.datetime :expires_at
      t.datetime :revoked_at
      t.datetime :last_used_at
      t.timestamps
    end

    add_index :project_publication_tokens, :public_id, unique: true
    add_index :project_publication_tokens, :token_digest, unique: true
    add_index :project_publication_tokens, %i[project_id revoked_at]
  end
end
