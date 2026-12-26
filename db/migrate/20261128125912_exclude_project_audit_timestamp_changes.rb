# frozen_string_literal: true

class ExcludeProjectAuditTimestampChanges < ActiveRecord::Migration[8.1]
  def change
    update_trigger :logidze_on_projects,
      on: :projects,
      version: 3,
      revert_to_version: 2
  end
end
