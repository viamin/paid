# frozen_string_literal: true

# @spec POSTGRESQL-PERSISTENCE-050
class ValidateProjectsGitPushFallbackTokenForeignKey < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    validate_foreign_key :projects, :github_tokens, column: :git_push_fallback_token_id
  end

  def down
  end
end
