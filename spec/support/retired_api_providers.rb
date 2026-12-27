# frozen_string_literal: true

# Builders for records that predate a provider's direct-API retirement.
# Saving such a record is refused today, so the fixtures are written without
# validation: they reproduce the state an account was left in when the
# provider shut down, not a configuration Paid still accepts.
module RetiredApiProviders
  SERVICE_TYPE = "inception"
  MODEL_ID = "mercury-2"

  module_function

  # An API key that still points at the retired provider.
  def create_api_key(user:, service_type: SERVICE_TYPE)
    key = FactoryBot.create(:provider_api_key, user: user)
    key.update_column(:api_service_type, service_type)
    key.reload
  end

  # A direct-outbound runner that still points at the retired provider.
  def create_runner(user:, runner_key: "opencode", model: MODEL_ID)
    key = create_api_key(user: user)
    runner = FactoryBot.build(
      :runner,
      user: user,
      runner_key: runner_key,
      auth_type: "api_key",
      provider_api_key: key,
      config: { runner_key => { "api_provider" => SERVICE_TYPE, "model" => model } }
    )
    runner.save!(validate: false)
    runner
  end
end
