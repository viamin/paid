class RemoveImplicitDefaultAgentRunner < ActiveRecord::Migration[8.1]
  def change
    change_column_default :user_settings, :default_agent_runner, from: "claude", to: ""
  end
end
