# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Standalone text credentials" do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:runner) { create(:runner, user: user, runner_key: "codex") }
  let(:valid_codex_auth) { file_fixture("codex_auth_valid.json").read }

  context "with a lease-bound Claude identity" do # @spec SUBSCRIPTION-RUNNER-AUTH-022
    let(:runner) { create(:runner, user:, runner_key: "claude", auth_type: "subscription") }
    let(:native) do
      JSON.generate("claudeAiOauth" => { "accessToken" => "access", "refreshToken" => "refresh",
        "expiresAt" => 8.hours.from_now.iso8601 })
    end
    let(:credential) { create(:runner_credential, account:, runner:, token: native, expires_at: 8.hours.from_now) }

    it "materializes the pinned generation without recursively acquiring its lease" do
      identity = Containers::StandaloneTextCredential.issue(account:, runner:, expires_in: 30, credential:)
      expect(Runners::ManagedCredentialLifecycle).not_to receive(:refresh_if_near_expiry!)
      post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("files").fetch("/home/agent/.claude/.credentials.json")).to eq(native)
    end

    it "rejects an identity after reconnecting the selected record" do
      identity = Containers::StandaloneTextCredential.issue(account:, runner:, expires_in: 30, credential:)
      credential.update!(token: "new-login")
      post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }
      expect(response).to have_http_status(:service_unavailable)
      expect(response.body).not_to include("new-login", "access", "refresh")
    end

    it "never materializes another account's credential" do
      other = create(:runner_credential, runner_key: "claude", token: native)
      identity = Containers::StandaloneTextCredential.issue(account:, runner:, expires_in: 30, credential: other)
      post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }
      expect(response).to have_http_status(:service_unavailable)
    end
  end

  def materialization_double(secret: "materialized")
    Runners::SubscriptionAuthProviders::Materialization.new(
      supported: true, mode: "native_file", env: {},
      files: { "/home/agent/.codex/auth.json" => secret }, redacted_metadata: {}, error: nil
    )
  end

  def bound_codex_identity(credential, materialization_id: nil)
    identity = { account_id: account.id, runner_id: runner.id, credential_id: credential.id,
      credential_generation: credential.updated_at.iso8601(6) }
    identity[:materialization_id] = materialization_id if materialization_id
    Rails.application.message_verifier("standalone-text-credential").generate(
      identity, expires_in: 30, purpose: "standalone-text-credential")
  end

  # @spec SUBSCRIPTION-RUNNER-AUTH-002
  it "signs the generation of a refreshed Codex materialization" do
    credential = create(:runner_credential, account: account, runner: runner,
      token: valid_codex_auth, expires_at: 1.minute.from_now)
    refreshed = JSON.parse(valid_codex_auth)
    refreshed["tokens"]["access_token"] = fresh_codex_access_token(account_id: refreshed.fetch("tokens").fetch("account_id"))
    stub_codex_harness_exchange(refreshed)
    provider = instance_double(Runners::SubscriptionAuthProviders::Codex, materialize: materialization_double)
    allow(Runners::SubscriptionAuthProviders).to receive(:for_runner).with("codex").and_return(provider)
    identity = bound_codex_identity(credential, materialization_id: "execution-one")

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    receipt = response.parsed_body.dig("materialization_receipt", "content")
    expect(response).to have_http_status(:ok)
    expect(receipt).to be_present
    source = Rails.application.message_verifier("standalone-text-credential")
      .verified(receipt, purpose: "standalone-text-materialization").symbolize_keys
    expect(source).to include(credential_id: credential.id, credential_generation: credential.reload.updated_at.iso8601(6),
      materialization_id: "execution-one", account_id: account.id, runner_id: runner.id)
    expect(Containers::StandaloneTextCredential.verify(receipt)).to be_nil
  end

  # @spec SUBSCRIPTION-RUNNER-AUTH-002
  it "retains signed Codex provenance when another credential becomes latest" do
    credential = create(:runner_credential, account: account, runner: runner,
      token: valid_codex_auth, expires_at: 1.day.from_now)
    provider = instance_double(Runners::SubscriptionAuthProviders::Codex, materialize: materialization_double)
    allow(Runners::SubscriptionAuthProviders).to receive(:for_runner).with("codex").and_return(provider)
    identity = bound_codex_identity(credential)
    newer_auth = JSON.parse(valid_codex_auth)
    newer_auth["tokens"]["refresh_token"] = "v1.newer-credential-refresh-token"
    create(:runner_credential, account: account, runner: runner,
      token: JSON.generate(newer_auth), expires_at: 1.day.from_now)

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    expect(response).to have_http_status(:ok)
    expect(provider).to have_received(:materialize).with(secret: credential.token)
  end

  # @spec SUBSCRIPTION-RUNNER-AUTH-002
  it "rejects a stale bound Codex generation" do
    credential = create(:runner_credential, account: account, runner: runner,
      token: valid_codex_auth, expires_at: 1.day.from_now)
    identity = bound_codex_identity(credential)
    credential.update!(updated_at: credential.updated_at + 1.second)

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).not_to have_key("files")
    expect(credential.reload.last_used_at).to be_nil
  end

  # @spec SUBSCRIPTION-RUNNER-AUTH-002
  it "does not replace a revoked bound Codex credential with a newer record" do
    credential = create(:runner_credential, account: account, runner: runner,
      token: valid_codex_auth, expires_at: 1.day.from_now)
    identity = bound_codex_identity(credential)
    credential.update!(revoked_at: Time.current)
    newer = create(:runner_credential, account: account, runner: runner,
      token: valid_codex_auth, expires_at: 1.day.from_now)

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).not_to have_key("files")
    expect(newer.reload.last_used_at).to be_nil
  end

  # @spec SUBSCRIPTION-RUNNER-AUTH-002
  it "does not replace a wrong-account binding with the account credential" do
    local = create(:runner_credential, account: account, runner: runner,
      token: valid_codex_auth, expires_at: 1.day.from_now)
    foreign = create(:runner_credential, account: create(:account), runner_key: "codex",
      token: valid_codex_auth, expires_at: 1.day.from_now)
    identity = bound_codex_identity(foreign)

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).not_to have_key("files")
    expect(local.reload.last_used_at).to be_nil
  end

  # @spec LLM-ROUTING-003 LLM-ROUTING-005
  it "materializes only the credential selected by a scoped proxy identity" do
    credential = create(:runner_credential, account: account, runner: runner)
    provider = instance_double(Runners::SubscriptionAuthProviders::Codex, materialize: materialization_double)
    allow(Runners::SubscriptionAuthProviders).to receive(:for_runner).with("codex").and_return(provider)
    identity = Containers::StandaloneTextCredential.issue(account: account, runner: runner, expires_in: 30)

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq("env" => {}, "files" => { "/home/agent/.codex/auth.json" => "materialized" })
    expect(credential.reload.last_used_at).to be_present
  end

  # @spec SUBSCRIPTION-RUNNER-AUTH-009
  it "materializes the credential bound to the proxy identity" do
    bound_credential = create(:runner_credential, account: account, runner: runner)
    newer_credential = create(:runner_credential, account: account, runner: runner)
    provider = instance_double(Runners::SubscriptionAuthProviders::Codex, materialize: materialization_double)
    allow(Runners::SubscriptionAuthProviders).to receive(:for_runner).with("codex").and_return(provider)
    identity = Containers::StandaloneTextCredential.issue(account: account, runner: runner,
      credential: bound_credential, expires_in: 30)

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    expect(response).to have_http_status(:ok)
    expect(provider).to have_received(:materialize).with(secret: bound_credential.token)
    expect(bound_credential.reload.last_used_at).to be_present
    expect(newer_credential.reload.last_used_at).to be_nil
  end

  # @spec LLM-ROUTING-003 LLM-ROUTING-005 SUBSCRIPTION-RUNNER-AUTH-005
  it "refreshes a near-expiry managed credential before materializing it" do
    credential = create(:runner_credential, account: account, runner: runner,
      token: valid_codex_auth, expires_at: 1.minute.from_now)
    refreshed = JSON.parse(valid_codex_auth)
    refreshed["tokens"]["access_token"] = fresh_codex_access_token(account_id: refreshed.fetch("tokens").fetch("account_id"))
    stub_codex_harness_exchange(refreshed)
    provider = instance_double(Runners::SubscriptionAuthProviders::Codex)
    allow(provider).to receive(:materialize).and_return(materialization_double(secret: "fresh"))
    allow(Runners::SubscriptionAuthProviders).to receive(:for_runner).with("codex").and_return(provider)
    identity = Containers::StandaloneTextCredential.issue(account: account, runner: runner, expires_in: 30)

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(credential.reload.token)["tokens"]["access_token"]).to eq(refreshed.fetch("tokens").fetch("access_token"))
    expect(provider).to have_received(:materialize)
      .with(hash_including(secret: a_string_including(refreshed.fetch("tokens").fetch("access_token"))))
  end

  # @spec LLM-ROUTING-011 SUBSCRIPTION-RUNNER-AUTH-006
  it "recovers an expired unrevoked Codex credential before isolated materialization" do
    credential = create(:runner_credential, account: account, runner: runner,
      token: valid_codex_auth, expires_at: 1.minute.ago)
    refreshed = JSON.parse(valid_codex_auth)
    refreshed["tokens"]["access_token"] = fresh_codex_access_token(account_id: refreshed.fetch("tokens").fetch("account_id"))
    refreshed["tokens"]["expires_at"] = 1.hour.from_now.utc.iso8601
    stub_codex_harness_exchange(refreshed)
    provider = instance_double(Runners::SubscriptionAuthProviders::Codex)
    allow(provider).to receive(:materialize).and_return(materialization_double(secret: "fresh"))
    allow(Runners::SubscriptionAuthProviders).to receive(:for_runner).with("codex").and_return(provider)
    identity = Containers::StandaloneTextCredential.issue(account: account, runner: runner, expires_in: 30)

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    expect(response).to have_http_status(:ok)
    expect(credential.reload).to be_active
    expect(provider).to have_received(:materialize)
      .with(hash_including(secret: a_string_including(refreshed.fetch("tokens").fetch("access_token"))))
  end

  # @spec LLM-ROUTING-011 SUBSCRIPTION-RUNNER-AUTH-006
  it "rejects an expired credential when the pre-run refresh exchange fails" do
    credential = create(:runner_credential, account: account, runner: runner,
      token: valid_codex_auth, expires_at: 1.minute.from_now)
    stub_codex_harness_exchange({ "error" => "invalid_grant" })
    provider = instance_double(Runners::SubscriptionAuthProviders::Codex)
    allow(provider).to receive(:materialize)
    allow(Runners::SubscriptionAuthProviders).to receive(:for_runner).with("codex").and_return(provider)
    identity = Containers::StandaloneTextCredential.issue(account: account, runner: runner, expires_in: 30)

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to eq("error" => "Managed subscription credential requires reconnecting")
    expect(credential.reload.token).to eq(valid_codex_auth)
    expect(provider).not_to have_received(:materialize)
  end

  # @spec LLM-ROUTING-011 SUBSCRIPTION-RUNNER-AUTH-006
  it "uses an older fresh credential when the newest expired credential cannot refresh" do
    fresh = create(:runner_credential, account: account, runner: runner, token: valid_codex_auth,
      expires_at: 1.hour.from_now)
    expired = JSON.parse(valid_codex_auth).tap { |payload| payload["tokens"].delete("refresh_token") }
    create(:runner_credential, account: account, runner: runner, token: JSON.generate(expired), expires_at: 1.minute.ago)
    provider = instance_double(Runners::SubscriptionAuthProviders::Codex)
    allow(provider).to receive(:materialize).and_return(materialization_double)
    allow(Runners::SubscriptionAuthProviders).to receive(:for_runner).with("codex").and_return(provider)
    identity = Containers::StandaloneTextCredential.issue(account: account, runner: runner, expires_in: 30)

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    expect(response).to have_http_status(:ok)
    expect(provider).to have_received(:materialize).with(hash_including(secret: fresh.token))
  end

  # @spec LLM-ROUTING-003 LLM-ROUTING-005
  it "materializes an API key only under the signed identity's requested environment names" do
    api_key = create(:runner_api_key, user: user, api_service_type: "openai", api_key: "selected-secret")
    runner.update!(auth_type: "api_key", provider_api_key: api_key)
    identity = Containers::StandaloneTextCredential.issue(account: account, runner: runner,
      expires_in: 30, env_keys: [ "OPENAI_API_KEY" ])

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq("env" => { "OPENAI_API_KEY" => "selected-secret" }, "files" => {})
  end

  # @spec LLM-ROUTING-002 LLM-ROUTING-006
  it "rejects an invalid identity without exposing credential material" do
    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer invalid" }

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to eq("error" => "Invalid standalone text credential")
  end

  # @spec LLM-ROUTING-002 LLM-ROUTING-006
  it "rejects an identity when its selected runner is discarded before materialization" do
    create(:runner_credential, account: account, runner: runner)
    identity = Containers::StandaloneTextCredential.issue(account: account, runner: runner, expires_in: 30)
    runner.update_column(:discarded_at, Time.current)

    post "/api/proxy/standalone-text-credential", headers: { "Authorization" => "Bearer #{identity}" }

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to eq("error" => "Invalid standalone text credential")
  end
end
