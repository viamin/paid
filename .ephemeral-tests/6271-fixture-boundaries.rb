# frozen_string_literal: true

# Never-merge diagnostic: reproduce two independently observed fixture failures.
require "rails_helper"

RSpec.configure do |config|
  config.before do |example|
    if example.metadata[:file_path].end_with?("/migrations/add_account_to_service_containers_spec.rb")
      FactoryBot.create(:user)
    end
  end

  config.around do |example|
    targeted = example.full_description == "Capacity::DockerSnapshot.call still counts labeled live agent containers when sampling budget exhaustion skips stats collection"
    unless targeted
      example.run
      next
    end

    connection = ActiveRecord::Base.connection
    original = connection.select_one("SELECT last_value, is_called FROM agent_runs_id_seq")
    connection.execute("SELECT setval('agent_runs_id_seq', 2730, false)")
    begin
      example.run
    ensure
      current = connection.select_value("SELECT last_value FROM agent_runs_id_seq").to_i
      maximum = connection.select_value("SELECT COALESCE(MAX(id), 1) FROM agent_runs").to_i
      value = [ original.fetch("last_value").to_i, current, maximum ].max
      connection.execute("SELECT setval('agent_runs_id_seq', #{value}, true)")
    end
  end

  config.append_before do |example|
    if example.full_description == "Capacity::DockerSnapshot.call still counts labeled live agent containers when sampling budget exhaustion skips stats collection"
      ActiveRecord::Base.connection.execute("SELECT setval('agent_runs_id_seq', 2731, false)")
    end
  end
end
