# frozen_string_literal: true

# @spec POSTGRESQL-PERSISTENCE-049
class ValidateProjectsGithubInstallationForeignKey < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    validate_foreign_key :projects, :github_installations, column: :github_installation_id
  end

  def down
  end
end
