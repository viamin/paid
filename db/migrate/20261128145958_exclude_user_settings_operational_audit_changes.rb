# frozen_string_literal: true

class ExcludeUserSettingsOperationalAuditChanges < ActiveRecord::Migration[8.1]
  def change
    update_trigger :logidze_on_user_settings,
      on: :user_settings,
      version: 2,
      revert_to_version: 1
  end
end
