# frozen_string_literal: true

require "rails_helper"
require "open3"

RSpec.describe Activities::RunAgentActivity, :no_db do # @spec SUBSCRIPTION-RUNNER-AUTH-022
  subject(:activity) { described_class.new }

  %w[claude codex gemini copilot opencode omp].each do |runner|
    it "does not execute #{runner} with proxy auth when its managed login is absent" do
      command = activity.send(:subscription_auth_command, runner, [ "printf", "%s" ], "executed")
      stdout, stderr, status = Open3.capture3({ "PAID_#{runner.upcase}_SUBSCRIPTION_AUTH" => "0" }, *command)

      expect(status.exitstatus).to eq(78)
      expect(stdout).to be_empty
      expect(stderr).to include("Runner Logins")
    end
  end

  it "unsets the proxy API key before executing a managed Codex command" do
    command = activity.send(:subscription_auth_command, "codex",
      [ RbConfig.ruby, "-e", 'puts ENV.key?("OPENAI_API_KEY")' ], "prompt")
    stdout, stderr, status = Open3.capture3(
      { "PAID_CODEX_SUBSCRIPTION_AUTH" => "1", "OPENAI_API_KEY" => "synthetic-key" }, *command
    )

    expect(status).to be_success
    expect(stdout.strip).to eq("false")
    expect(stderr).to be_empty
  end

  it "unsets forwarded GitHub tokens before executing a managed Copilot command" do
    command = activity.send(:subscription_auth_command, "copilot",
      [ RbConfig.ruby, "-e", 'puts ENV.values_at("COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN").any?' ], "prompt")
    stdout, _, status = Open3.capture3(
      { "PAID_COPILOT_SUBSCRIPTION_AUTH" => "1", "COPILOT_GITHUB_TOKEN" => "synthetic-key",
        "GH_TOKEN" => "synthetic-key", "GITHUB_TOKEN" => "synthetic-key" }, *command
    )

    expect(status).to be_success
    expect(stdout.strip).to eq("false")
  end
end
