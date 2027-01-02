# frozen_string_literal: true

# @spec NOTIFICATION-SEVERITY-020
class AddShowNavigationBadgesToUserSettings < ActiveRecord::Migration[8.1]
  def change
    add_column :user_settings, :show_navigation_badges, :boolean, default: true, null: false
  end
end
