# frozen_string_literal: true

class AddApiRunnerDockerHostIdentifierToTenantSettings < ActiveRecord::Migration[8.1]
  def up
    add_column :tenant_settings, :api_runner_docker_host_identifier, :string,
      comment: "Account API runner host preference; must match an enabled runtime-configured Docker host."

    safety_assured do
      execute <<~SQL.squish
        UPDATE tenant_settings
        SET api_runner_docker_host_identifier = NULLIF(BTRIM(runner_preferences ->> 'api_runner_docker_host_identifier'), ''),
            runner_preferences = runner_preferences - 'api_runner_docker_host_identifier'
        WHERE runner_preferences ? 'api_runner_docker_host_identifier'
      SQL
    end
  end

  def down
    safety_assured do
      execute <<~SQL.squish
        UPDATE tenant_settings
        SET runner_preferences = jsonb_set(
          runner_preferences,
          '{api_runner_docker_host_identifier}',
          to_jsonb(api_runner_docker_host_identifier)
        )
        WHERE api_runner_docker_host_identifier IS NOT NULL
      SQL
    end

    remove_column :tenant_settings, :api_runner_docker_host_identifier
  end
end
