# frozen_string_literal: true

class AllowDeletedActorsForReviewDependencyBuilds < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    change_column_null :review_dependency_builds, :user_id, true
    remove_foreign_key :review_dependency_builds, :users
    add_foreign_key :review_dependency_builds, :users, on_delete: :nullify, validate: false
    validate_foreign_key :review_dependency_builds, :users
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Historical build actors may have been deleted"
  end
end
