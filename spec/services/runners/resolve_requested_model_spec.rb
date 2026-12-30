# frozen_string_literal: true

require "rails_helper"

# @spec RUNNER-FALLBACK-024
RSpec.describe Runners::ResolveRequestedModel do
  let(:project) { create(:project) }
  let(:user) { project.effective_owner }
  let(:api_key) { create(:runner_api_key, user: user, api_service_type: "anthropic") }
  let(:runner) { create(:runner, user: user, runner_key: "claude", auth_type: "api_key", provider_api_key: api_key) }

  it "does not substitute a tier-equivalent model when the requested model is incompatible" do
    model = create(:llm_model, model_id: "gpt-6-astra", display_name: "GPT Astra", provider: "openai")

    result = described_class.call(runner: runner, project: project, model_id: model.model_id)

    expect(result).to be_failure
    expect(result.error_type).to eq(:incompatible)
  end

  it "rejects a stored canonical pin that now resolves only as an alias" do
    model = create(:llm_model, :openai, model_id: "gpt-6-astra")
    candidate = create(:runner, user:, runner_key: "codex")
    run = create(:agent_run, project:, runner: candidate, requested_model: "retired-id", requested_model_source: "explicit")
    create(:llm_model_alias, alias_name: run.requested_model, llm_model: model, effective_from: 1.day.ago)

    result = described_class.call(runner: candidate, project:, agent_run: run, model_id: run.requested_model)
    expect(result.error_type).to eq(:policy)
  end

  it "checks the candidate and pinned tier against execution policy without a selection" do
    model = create(:llm_model, :openai, tier: "high", model_id: "gpt-5.4")
    candidate = create(:runner, user:, runner_key: "codex")
    policy = create(:coordination_policy, :active, account: project.account, project:,
      policy_type: "execution", policy_key: "agent_execution")
    policy.current_version.update!(rules: { "controls" => { "max_model_tier" => "mid" } })
    result = described_class.call(runner: candidate, project:, model_id: model.model_id)
    expect(result.error_type).to eq(:policy)
  end

  it "rejects disabled and foreign connections" do
    model = create(:llm_model, :openai, model_id: "gpt-5.4")
    candidate = create(:runner, user:, runner_key: "codex")
    candidate.update_columns(enabled_for_agent_runs: false)
    foreign = create(:runner, user: create(:user), runner_key: "codex")
    [ candidate, foreign ].each do |connection|
      expect(described_class.call(runner: connection, project:, model_id: model.model_id)).to be_failure
    end
  end

  it "rejects a paid model for a free-model-policy runner" do
    free_model = create(:llm_model, :free, model_id: "openrouter/free-model", tier: "mid")
    paid_model = create(:llm_model, model_id: "openrouter/paid-model", provider: "openrouter", pricing_tier: "paid")
    openrouter_key = create(:runner_api_key, user: user, api_service_type: "openrouter")
    free_runner = create(:runner, user: user, runner_key: "opencode", auth_type: "api_key",
      provider_api_key: openrouter_key,
      config: { "opencode" => { "api_provider" => "openrouter", "model_policy" => "free" } },
      tier_model_ids: { "mid" => free_model.model_id })

    result = described_class.call(runner: free_runner, project: project, model_id: paid_model.model_id)

    expect(result).to be_failure
    expect(result.error_type).to eq(:policy)
    expect(result.error).to eq(
      "Model 'openrouter/paid-model' is not a free-pricing model; runner 'opencode' is free-model-policy"
    )
  end
end
