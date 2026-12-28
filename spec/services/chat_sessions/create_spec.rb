# frozen_string_literal: true

require "rails_helper"

# @spec CHAT-CONTAINER-PROVISIONING-001
# @spec CHAT-CONTAINER-PROVISIONING-005
RSpec.describe ChatSessions::Create do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }

  describe ".call" do
    it "creates an active inline-only session" do
      # @spec CHAT-API-001
      session = described_class.call(account: account, user: user)

      expect(session).to be_persisted
      expect(session.status).to eq("active")
      expect(session.container_capability).to eq("none")
      expect(session.created_by).to eq(user)
      expect(session.account).to eq(account)
      expect(session.idle_timeout_at).to be_within(5.seconds).of(30.minutes.from_now)
    end

    # @spec CHAT-API-030
    it "reuses the user's unstarted untitled personal session" do
      original = described_class.call(account: account, user: user)

      expect {
        reused = described_class.call(account: account, user: user)
        expect(reused).to eq(original)
      }.not_to change(ChatSession, :count)
    end

    # @spec CHAT-API-030
    it "applies explicit configuration to the user's reusable draft" do
      original = described_class.call(account: account, user: user)
      project = create(:project, account: account)
      runner = create_api_chat_runner
      options = { runner_id: runner.id, model: "gpt-4o", project_id: project.id,
                  system_prompt: "Use the selected project settings.",
                  metadata: { "source" => "configured-create", "model_tier" => "mid",
                              "requested_model_tier" => "low", "effective_tier" => "mid" }, auto_approve: true }

      configured = described_class.call(account: account, user: user, **options)

      expect(configured).to eq(original)
      expect(configured).to have_attributes(
        runner_id: runner.id,
        model: "gpt-4o",
        project_id: project.id,
        auto_approve: true
      )
      expect(configured.metadata).to include("source" => "configured-create", "requested_model_selection" => "explicit")
      expect(configured.metadata).not_to include("model_tier", "requested_model_tier", "effective_tier")
      expect(configured.messages.system.sole.content).to eq("Use the selected project settings.")
    end

    # @spec CHAT-API-030
    it "preserves a configured draft's container request when a create omits a container choice" do
      runner = create_api_chat_runner
      create_configured_container_draft(runner)

      reused = described_class.call(
        account: account,
        user: user,
        model: "gpt-4o",
        auto_approve: "0"
      )

      expect(reused.reload).to have_attributes(
        container_capability: "pending"
      )
    end

    # @spec CHAT-API-030
    it "provisions a reusable draft configured for a container" do
      original = described_class.call(account: account, user: user)

      configured = described_class.call(account: account, user: user, container_capability: "pending")

      expect(configured).to eq(original)
      expect(configured.container_capability).to eq("pending")
      expect(ChatSessions::ProvisionContainerJob).to have_been_enqueued.with(
        hash_including(chat_session_id: original.id, account_id: account.id)
      )
    end

    # @spec CHAT-API-030
    it "creates a new draft after the earlier session starts" do
      original = described_class.call(account: account, user: user)
      original.messages.create!(role: "user", content: "Start this chat")

      replacement = described_class.call(account: account, user: user)

      expect(original.reload.started_at).to be_present
      expect(original.title).to eq("Start this chat")
      expect(replacement).not_to eq(original)
      expect(ChatSession.unstarted_untitled_personal.where(created_by: user)).to contain_exactly(replacement)
    end

    # @spec CHAT-API-030
    it "creates a fresh draft instead of reusing the user's archived blank draft" do
      original = described_class.call(account: account, user: user)
      ChatSessions::Archive.call(chat_session: original)

      replacement = described_class.call(account: account, user: user)

      expect(replacement).not_to eq(original)
      expect(replacement.status).to eq("active")
      expect(original.reload.status).to eq("archived")
      expect(ChatSession.unstarted_untitled_personal.where(created_by: user)).to contain_exactly(replacement)
    end

    it "persists a system prompt as the first message" do
      # @spec CHAT-API-001
      session = described_class.call(account: account, user: user)

      system_message = session.messages.find_by(role: "system")
      expect(system_message).to be_present
      expect(system_message.content).to include("Paid")
    end

    it "uses a custom system prompt when provided" do
      # @spec CHAT-API-001
      session = described_class.call(
        account: account,
        user: user,
        system_prompt: "You are a test bot."
      )

      system_message = session.messages.find_by(role: "system")
      expect(system_message.content).to eq("You are a test bot.")
    end

    it "associates a project as primary when project_id is provided" do
      project = create(:project, account: account)
      session = described_class.call(
        account: account,
        user: user,
        project_id: project.id
      )

      expect(session.project).to eq(project)
    end

    it "resolves and associates a runner" do
      runner = create_api_chat_runner
      session = described_class.call(
        account: account,
        user: user,
        runner_id: runner.id,
        model: "gpt-4o"
      )

      expect(session.runner).to eq(runner)
      expect(session.model).to eq("gpt-4o")
    end

    # @spec CHAT-API-026 CHAT-SESSION-PREFERENCES-003
    it "preserves validated curated tier provenance" do
      runner = create_api_chat_runner
      session = described_class.call(
        account: account,
        user: user,
        runner_id: runner.id,
        model: "gpt-4o",
        metadata: {
          "model_tier" => "low",
          "requested_model" => "gpt-4o",
          "requested_runner_id" => runner.id,
          "requested_model_selection" => "explicit",
          "effective_model" => "gpt-4o",
          "effective_tier" => "low",
          "effective_runner_id" => runner.id
        }
      )

      expect(session.metadata).to include("model_tier" => "low", "effective_tier" => "low")
    end

    it "defaults to the first configured API-key chat runner" do
      non_chat_runner = create(:runner, user: user, runner_key: "claude")
      non_chat_runner.update!(enabled_for_chat: false)
      create(:runner, user: user, runner_key: "cursor", enabled_for_chat: true)
      chat_runner = create_api_chat_runner

      session = described_class.call(account: account, user: user)

      expect(session.runner).to eq(chat_runner)
      expect(session.runner).not_to eq(non_chat_runner)
    end

    # @spec CHAT-SESSION-PREFERENCES-003
    it "defaults a new OpenAI chat to the curated Low model" do
      runner = create(:runner, :api_key, user: user, runner_key: "opencode",
        provider_api_key: create(:provider_api_key, user: user, api_service_type: "openai"),
        config: { "opencode" => { "api_provider" => "openai", "model" => "gpt-5.6-luna" } })
      model = LlmModel.find_or_initialize_by(model_id: "gpt-5.6-luna")
      model.assign_attributes(display_name: "GPT-5.6 Luna", provider: "openai", category: "coding",
        tier: "low", capability_score: 9.0, pricing_tier: "paid", catalog_source: "seeded",
        supports_tools: true, active: true)
      model.save!

      session = described_class.call(account: account, user: user, runner_id: runner.id)

      expect(session.model).to eq("gpt-5.6-luna")
      expect(session.metadata).to include("model_tier" => "low")
    end

    # @spec CHAT-SESSION-PREFERENCES-003 CHAT-API-026
    it "creates an automatic chat with a Medium model when Low is absent" do
      runner = create(:runner, :api_key, user: user, runner_key: "opencode",
        provider_api_key: create(:provider_api_key, user: user, api_service_type: "openai"),
        config: { "opencode" => { "api_provider" => "openai", "model" => "chat-mid-only" } })
      model = LlmModel.find_or_initialize_by(model_id: "chat-mid-only")
      model.assign_attributes(provider: "openai", display_name: "Chat Mid Only", category: "coding",
        tier: "mid", capability_score: 8.0, pricing_tier: "paid", catalog_source: "seeded", supports_tools: true, active: true)
      model.save!

      session = described_class.call(account: account, user: user, runner_id: runner.id)

      expect(session).to have_attributes(model: "chat-mid-only")
      expect(session.metadata).to include(
        "requested_model_selection" => "automatic",
        "model_tier" => "mid",
        "model_substitution_reason" => "preferred_tier_unavailable"
      )
    end

    # @spec CHAT-API-026
    it "drops stale explicit request provenance when selecting a model automatically" do
      runner = create(:runner, :api_key, user: user, runner_key: "opencode",
        provider_api_key: create(:provider_api_key, user: user, api_service_type: "openai"),
        config: { "opencode" => { "api_provider" => "openai", "model" => "chat-mid-only" } })
      model = LlmModel.find_or_initialize_by(model_id: "chat-mid-only")
      model.assign_attributes(provider: "openai", display_name: "Chat Mid Only", category: "coding",
        tier: "mid", capability_score: 8.0, pricing_tier: "paid", catalog_source: "seeded", supports_tools: true, active: true)
      model.save!

      session = described_class.call(account: account, user: user, runner_id: runner.id,
        metadata: { "requested_model" => "stale-user-choice", "requested_runner_id" => 999_999,
                    "requested_model_selection" => "explicit" })

      expect(session.metadata).to include("requested_model_selection" => "automatic", "effective_model" => "chat-mid-only")
      expect(session.metadata).not_to include("requested_model", "requested_runner_id")
    end

    # @spec CHAT-API-018
    it "leaves a new free-policy chat unpinned for per-request model selection" do
      runner = create(:runner, :api_key, user: user, runner_key: "opencode",
        provider_api_key: create(:provider_api_key, user: user, api_service_type: "openrouter"),
        config: { "opencode" => { "api_provider" => "openrouter", "model_policy" => "free" } })

      session = described_class.call(account: account, user: user, runner_id: runner.id)

      expect(session.model).to be_nil
      expect(session.metadata).not_to have_key("model_tier")
    end

    it "prefers a configured API-key runner when one is available" do
      default_runner = create(:runner, user: user, runner_key: "claude")
      api_key_record = create(:provider_api_key, user: user, api_key: "sk-openrouter-test", api_service_type: "openrouter")
      configured_runner = create(:runner, :api_key,
        user: user,
        runner_key: "opencode",
        provider_api_key: api_key_record,
        config: { "opencode" => { "api_provider" => "openrouter", "model" => "moonshotai/kimi-k2" } }
      )
      model = LlmModel.find_or_initialize_by(model_id: "moonshotai/kimi-k2")
      model.assign_attributes(display_name: "Kimi K2", provider: "openrouter", category: "coding",
        tier: "low", capability_score: 8.0, pricing_tier: "paid", catalog_source: "manual",
        supports_tools: true, active: true)
      model.save!

      session = described_class.call(account: account, user: user)

      expect(session.runner).to eq(configured_runner)
      expect(session.runner).not_to eq(default_runner)
    end

    it "accepts provider_id as a legacy alias for runner_id" do
      runner = create_api_chat_runner
      session = described_class.call(
        account: account,
        user: user,
        provider_id: runner.id
      )

      expect(session.runner).to eq(runner)
    end

    it "raises when an inline chat runner cannot build an API chat client" do
      runner = create(:runner, user: user, runner_key: "codex", auth_type: "subscription", enabled_for_chat: true)

      expect {
        described_class.call(account: account, user: user, runner_id: runner.id)
      }.to raise_error(ArgumentError, /API-key chat runner/)
    end

    it "raises when runner belongs to a different account" do
      other_account = create(:account)
      other_user = create(:user, account: other_account)
      runner = create(:runner, user: other_user)

      expect {
        described_class.call(account: account, user: user, runner_id: runner.id)
      }.to raise_error(ArgumentError, /same account/)
    end

    it "raises when the selected runner is not enabled for chat" do
      runner = create(:runner, user: user, enabled_for_chat: false)

      expect {
        described_class.call(account: account, user: user, runner_id: runner.id)
      }.to raise_error(ArgumentError, /enabled for chat/)
    end

    it "creates a pending container-backed session" do
      session = described_class.call(account: account, user: user, container_capability: "pending")

      expect(session.container_capability).to eq("pending")
      expect(session.container_requested_at).to be_present
    end

    it "enqueues background provisioning for a pending session" do
      expect {
        described_class.call(account: account, user: user, container_capability: "pending")
      }.to have_enqueued_job(ChatSessions::ProvisionContainerJob)
        .with(hash_including(chat_session_id: kind_of(Integer), account_id: account.id))
    end

    it "returns the session and schedules a recheck when account-scoped provisioning enqueue is saturated" do
      allow(ChatSessions::ProvisionContainerJob).to receive(:perform_later)
        .and_raise(GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError)
      allow(Rails.logger).to receive(:info).and_call_original

      session = nil
      expect {
        session = described_class.call(account: account, user: user, container_capability: "pending")
      }.to have_enqueued_job(ChatSessions::ReenqueuePendingProvisionJob)
        .with(account_id: account.id)

      expect(session).to be_persisted
      expect(session.container_capability).to eq("pending")
      expect(Rails.logger).to have_received(:info).with(
        hash_including(
          message: "chat_sessions.create.provision_container_job_deferred",
          chat_session_id: session.id,
          account_id: account.id
        )
      )
    end

    it "does not block on provisioning (returns the session immediately)" do
      session = described_class.call(account: account, user: user, container_capability: "pending")

      expect(session).to be_persisted
      expect(session.container_capability).to eq("pending")
    end

    it "does not enqueue provisioning for an inline-only session" do
      expect {
        described_class.call(account: account, user: user)
      }.not_to have_enqueued_job(ChatSessions::ProvisionContainerJob)
    end

    it "defers eager-disabled container requests to the lazy provisioning path" do
      account.tenant_setting!.update!(features: { "chat_settings" => { "chat_eager_provisioning" => false } })

      session = nil
      expect {
        session = described_class.call(account: account, user: user, container_capability: "pending")
      }.not_to have_enqueued_job(ChatSessions::ProvisionContainerJob)

      expect(session.container_capability).to eq("none")
      expect(session.container_requested_at).to be_nil
    end

    it "enqueues background provisioning when eager provisioning is enabled" do
      account.tenant_setting!.update!(features: { "chat_settings" => { "chat_eager_provisioning" => true } })

      expect {
        described_class.call(account: account, user: user, container_capability: "pending")
      }.to have_enqueued_job(ChatSessions::ProvisionContainerJob)
        .with(hash_including(chat_session_id: kind_of(Integer), account_id: account.id))
    end

    it "raises for invalid container capability" do
      expect {
        described_class.call(account: account, user: user, container_capability: "invalid")
      }.to raise_error(ArgumentError, /container_capability/)
    end

    it "rejects lifecycle-only container capabilities at creation time" do
      %w[provisioning ready failed stopped].each do |capability|
        expect {
          described_class.call(account: account, user: user, container_capability: capability)
        }.to raise_error(ArgumentError, /container_capability/)
      end
    end

    it "raises when account is nil" do
      expect {
        described_class.call(account: nil, user: user)
      }.to raise_error(ArgumentError, /account/)
    end

    it "raises when user is nil" do
      expect {
        described_class.call(account: account, user: nil)
      }.to raise_error(ArgumentError, /user/)
    end

    it "sets a title when provided" do
      session = described_class.call(account: account, user: user, title: "Debug session")

      expect(session.title).to eq("Debug session")
    end

    it "persists popup page context metadata when provided" do
      session = described_class.call(
        account: account,
        user: user,
        metadata: {
          "entry_point" => "popup",
          "page_context" => {
            "url" => "https://paid.example.test/projects/42",
            "page_title" => "Acme API - Projects - Paid",
            "project_name" => "Acme API"
          }
        }
      )

      expect(session.metadata).to include(
        "entry_point" => "popup",
        "page_context" => include(
          "url" => "https://paid.example.test/projects/42",
          "project_name" => "Acme API"
        )
      )
    end
  end

  def create_api_chat_runner
    model = LlmModel.find_or_initialize_by(model_id: "moonshotai/kimi-k2")
    model.assign_attributes(display_name: "Kimi K2", provider: "openrouter", category: "coding",
      tier: "low", capability_score: 8.0, pricing_tier: "paid", catalog_source: "manual",
      supports_tools: true, active: true)
    model.save!
    create(:runner, :api_key, user: user, runner_key: "opencode",
      provider_api_key: create(:provider_api_key, user: user, api_service_type: "openrouter"),
      config: { "opencode" => { "api_provider" => "openrouter", "model" => "moonshotai/kimi-k2" } })
  end

  def create_configured_container_draft(runner)
    described_class.call(
      account: account,
      user: user,
      container_capability: "pending",
      runner_id: runner.id,
      model: "gpt-4o",
      system_prompt: "Keep this prompt.",
      auto_approve: true
    )
  end
end
