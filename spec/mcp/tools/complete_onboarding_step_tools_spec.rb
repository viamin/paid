# frozen_string_literal: true

require "rails_helper"
require "ostruct"

# @spec ONBOARD-CHAT-005 ONBOARD-CHAT-006 ONBOARD-CHAT-007 ONBOARD-CHAT-008 ONBOARD-CHAT-010
RSpec.describe Tools::CompleteOnboardingStep do
  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, account:) }
  let(:session) { create(:chat_session, account:, created_by: user) }

  it "reports setup state without exposing credentials" do
    create(:onboarding_step, account:, step: "account_profile", status: "completed")
    create(:github_token, account:)

    result = Tools::GetOnboardingStatus.new(user:, session:).call
    capabilities = Tools::GetAccountCapabilities.new(user:, session:).call

    expect(result[:checklist]).to include(github_credential: true)
    expect(capabilities[:github_tokens].first).not_to have_key("token")
  end

  # @spec ONBOARD-CHAT-016
  it "reports App readiness and repository coverage without exposing secrets" do
    installation = create(:github_installation, account:, accessible_repositories: [ { "full_name" => "acme/covered" } ])
    token = create(:github_token, account:, accessible_repositories: [ { "full_name" => "acme/pat-covered" } ])
    allow(Github::AppRegistry).to receive(:configured?).and_return(true)

    capabilities = Tools::GetAccountCapabilities.new(user:, session:).call

    expect(capabilities[:github_app]).to eq(
      configured: true,
      install_url: "/github_app/install",
      credential_settings_url: "/github_tokens/new"
    )
    expect(capabilities[:github_installations]).to include(
      hash_including(id: installation.id, repositories: [ { "full_name" => "acme/covered" } ], repository_access_status: "available")
    )
    expect(capabilities[:github_tokens]).to include(
      hash_including("id" => token.id, "repositories" => [ { "full_name" => "acme/pat-covered" } ])
    )
    expect(capabilities.to_json).not_to include(token.token)
  end

  # @spec ONBOARD-CHAT-016
  it "withholds the App install link when the deployment is unconfigured" do
    allow(Github::AppRegistry).to receive(:configured?).and_return(false)

    capabilities = Tools::GetAccountCapabilities.new(user:, session:).call

    expect(capabilities[:github_app]).to eq(
      configured: false,
      install_url: nil,
      credential_settings_url: "/github_tokens/new"
    )
  end

  # @spec ONBOARD-CHAT-016
  it "identifies an installation awaiting repository synchronization" do
    installation = create(:github_installation, account:, accessible_repositories: [], repositories_synced_at: nil)
    allow(Github::InstallationRepositories).to receive(:fetch)
      .with(installation_id: installation.github_installation_id)
      .and_raise(Github::InstallationRepositories::Error, "GitHub unavailable")

    capabilities = Tools::GetAccountCapabilities.new(user:, session:).call

    expect(capabilities[:github_installations]).to include(
      hash_including(id: installation.id, repositories: [], repository_access_status: "pending")
    )
  end

  # @spec ONBOARD-CHAT-016
  it "refreshes repository access for a callback-created installation whose cache is unsynchronized" do
    installation = create(:github_installation, account:, accessible_repositories: [], repositories_synced_at: nil)
    allow(Github::AppRegistry).to receive(:configured?).and_return(true)
    allow(Github::InstallationRepositories).to receive(:fetch)
      .with(installation_id: installation.github_installation_id)
      .and_return([ { "id" => 123, "full_name" => "acme/refreshed" } ])

    capabilities = Tools::GetAccountCapabilities.new(user:, session:).call

    expect(capabilities[:github_installations]).to include(
      hash_including(id: installation.id, repositories: [ { "id" => 123, "full_name" => "acme/refreshed" } ], repository_access_status: "available")
    )
    expect(installation.reload.accessible_repositories).to eq([ { "id" => 123, "full_name" => "acme/refreshed" } ])
  end

  it "requires confirmation before completing an onboarding step" do
    create(:onboarding_step, :in_progress, account:, step: "account_profile")

    expect {
      described_class.new(user:, session:).call(step: "account_profile", confirmed: false)
    }.to raise_error(ArgumentError, /Confirmation required/)
  end

  it "allows an account member to complete a configured onboarding step" do
    member = create(:user, :member, account:)
    create(:onboarding_step, :in_progress, account:, step: "account_profile")

    result = described_class.new(user: member, session:).call(step: "account_profile", confirmed: true)

    expect(result.fetch("status")).to eq("completed")
  end

  it "does not fast-forward default configuration without all setup prerequisites" do
    create(:onboarding_step, :in_progress, account:, step: "configure_defaults")

    expect {
      described_class.new(user:, session:).call(
        step: "configure_defaults", confirmed: true, metadata: { "operating_posture" => "standard" }
      )
    }.to raise_error(ArgumentError, /before configuring defaults/)

    expect(account.reload.onboarding_completed_at).to be_nil
  end

  it "applies the selected default posture before completing setup" do
    create(:onboarding_step, account:, step: "account_profile", status: "completed")
    create(:onboarding_step, account:, step: "github_token", status: "completed")
    create(:onboarding_step, account:, step: "first_project", status: "completed")
    create(:onboarding_step, :in_progress, account:, step: "configure_defaults")
    create(:github_token, account:)
    create(:project, account:)
    create(:runner, user:, enabled_for_chat: true, enabled_for_agent_runs: true)

    result = described_class.new(user:, session:).call(
      step: "configure_defaults", confirmed: true, metadata: { "operating_posture" => "standard" }
    )

    expect(result.fetch("metadata")).to include("operating_posture" => "standard")
    expect(account.reload.onboarding_completed_at).to be_present
  end

  it "includes each runner's batched health state and last quota check" do
    runner = create(:runner, user:)
    checked_at = 5.minutes.ago.change(usec: 0)
    create(:runner_state, :rate_limited, user:, runner_name: runner.state_key, metadata: {
      "quota_status" => { "available" => true, "checked_at" => checked_at.iso8601 }
    })

    result = Tools::ListRunners.new(user:, session:).call

    listed_runner = result.fetch(:runners).find { |item| item.fetch("id") == runner.id }
    expect(listed_runner).to include("health" => "rate_limited", "last_checked_at" => checked_at)
  end

  # @spec MODEL-POLICY-017
  it "serializes the runner ZDR declaration and derived provenance" do
    runner = create(:runner, user:, zero_data_retention: true)

    result = Tools::ListRunners.new(user:, session:).call

    listed_runner = result.fetch(:runners).find { |item| item.fetch("id") == runner.id }
    expect(listed_runner).to include(
      "zero_data_retention" => true,
      "zero_data_retention_provenance" => "user_declared"
    )
  end

  it "does not permit another user's provider API key" do
    other = create(:user, :owner, account: create(:account))
    key = create(:provider_api_key, user: other)
    allow(RunnerSupport).to receive(:addable_runner_keys).and_return([ "cursor" ])

    expect {
      Tools::CreateRunner.new(user:, session:).call(name: "Cursor", runner_key: "cursor", auth_type: "api_key", provider_api_key_id: key.id, confirmed: true)
    }.to raise_error(ActiveRecord::RecordNotFound)
  end

  it "creates an account-level tracker configuration" do
    result = Tools::CreateTrackerConfiguration.new(user:, session:).call(
      tracker_type: "github_issues", configurable_type: "Account", confirmed: true
    )

    expect(result).to include("tracker_type" => "github_issues", "configurable_type" => "Account")
  end

  it "returns the credential setup route for an OAuth tracker" do
    result = Tools::CreateTrackerConfiguration.new(user:, session:).call(
      tracker_type: "jira", configurable_type: "Account", confirmed: true
    )

    expect(result).to eq(status: "connect_required", connect_url: "/integration_credentials/new?service_key=jira")
  end

  it "does not complete a pending first-project step when creating a project" do
    Onboarding::StartOnboarding.call(account:)
    github_token = create(:github_token, account:)
    client = instance_double(GithubClient, repository: OpenStruct.new(
      id: 1, name: "paid", default_branch: "main", language: "Ruby"
    ))
    allow(GithubClient).to receive(:new).and_return(client)

    Tools::CreateProject.new(user:, session:).call(
      mode: "connect_existing", owner: "viamin", repo: "paid", github_token_id: github_token.id, confirmed: true
    )

    expect(account.onboarding_steps.find_by!(step: "first_project")).to be_pending
  end

  it "resolves the owner from a GitHub token when connecting a project" do
    github_token = create(:github_token, account:)
    client = instance_double(GithubClient, authenticated_login: "viamin", repository: OpenStruct.new(
      id: 1, name: "paid", default_branch: "main", language: "Ruby"
    ))
    allow(GithubClient).to receive(:new).and_return(client)

    result = Tools::CreateProject.new(user:, session:).call(
      mode: "connect_existing", repo: "paid", github_token_id: github_token.id, confirmed: true
    )

    expect(result).to include("owner" => "viamin", "repo" => "paid")
    expect(client).to have_received(:repository).with("viamin/paid")
  end

  # @spec ONBOARD-CHAT-016
  it "connects a covered repository with the selected GitHub App installation" do
    installation = create(:github_installation, account:, account_login: "acme",
      accessible_repositories: [ { "full_name" => "acme/paid" } ])
    client = instance_double(GithubClient, repository: OpenStruct.new(
      id: 1, name: "paid", default_branch: "main", language: "Ruby"
    ))
    allow(Github::AppInstallation).to receive(:token_for).and_return("installation-token")
    allow(GithubClient).to receive(:new).and_return(client)

    Tools::CreateProject.new(user:, session:).call(
      mode: "connect_existing", repo: "paid", github_installation_id: installation.id, confirmed: true
    )

    expect(client).to have_received(:repository).with("acme/paid")
  end

  # @spec ONBOARD-CHAT-016
  it "does not create a project before the selected App installation covers its repository" do
    installation = create(:github_installation, account:, account_login: "acme",
      accessible_repositories: [ { "full_name" => "acme/other" } ])

    expect {
      Tools::CreateProject.new(user:, session:).call(
        mode: "connect_existing", repo: "paid", github_installation_id: installation.id, confirmed: true
      )
    }.to raise_error(ArgumentError, /does not have access to acme\/paid/)
  end

  it "strips confirmation from onboarding write tools advertised to chat" do
    definitions = Tools::Registry.chat_definitions_for(user:, session:)

    %w[create_runner create_tracker_configuration create_project complete_onboarding_step].each do |name|
      expect(definitions.find { |definition| definition[:name] == name }.dig(:inputSchema, :properties)).not_to have_key(:confirmed)
    end
  end

  it "searches only the curated product docs corpus" do
    result = Tools::GetProductDocs.new(user:, session:).call(topic: "auto_merge")

    expect(result).to include(include("topic" => "auto_merge", "content" => a_string_including("Auto-merge")))
  end
end
