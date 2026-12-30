# frozen_string_literal: true

require "rails_helper"

# @spec MODEL-SELECTION-006, MODEL-SELECTION-007
RSpec.describe Models::RequestPolicy do
  let(:project) { create(:project) }

  it "requires an explicit request for versioned Astra and Fable IDs" do
    astra = create(:llm_model, model_id: "gpt-6-astra-2026-12-01", display_name: "GPT Astra", provider: "openai")
    fable = create(:llm_model, model_id: "claude-fable-5-1", display_name: "Claude Fable", provider: "anthropic")

    expect(described_class.call(project: project, model_id: astra.model_id, explicit: false).error).to include("explicit")
    expect(described_class.call(project: project, model_id: "anthropic/#{fable.model_id}", explicit: false).error).to include("explicit")
  end

  it "preserves a catalogued OpenRouter vendor slug and its qualified spelling" do
    model = create(:llm_model, provider: "openrouter", model_id: "moonshotai/kimi-k2-0905")

    expect(described_class.catalog_model(model.model_id)).to eq(model)
    expect(described_class.catalog_model("openrouter/#{model.model_id}")).to eq(model)
  end

  it "permits an explicit request but preserves project provider policy" do
    model = create(:llm_model, model_id: "gpt-6-astra", display_name: "GPT Astra", provider: "openai")

    expect(described_class.call(project: project, model_id: model.model_id, explicit: true).model).to eq(model)

    project.update!(model_preferences: { "llm_providers" => { "blocklist" => [ "openai" ] } })
    expect(described_class.call(project: project, model_id: model.model_id, explicit: true).error).to include("blocked")
  end

  it "rejects an explicit request that differs from the project required model" do
    required_model = create(:llm_model)
    requested_model = create(:llm_model)
    project.update!(model_preferences: { "required_model_id" => required_model.model_id })

    result = described_class.call(project: project, model_id: requested_model.model_id, explicit: true)

    expect(result.error).to eq("Model '#{requested_model.model_id}' violates project required model policy")
  end

  it "fails closed for a qualified request whose provider does not own the model" do
    create(:llm_model, model_id: "claude-fable-5", display_name: "Claude Fable", provider: "anthropic")

    expect(described_class.call(project: project, model_id: "openai/claude-fable-5", explicit: true).error).to include("Unknown")
  end

  it "rejects an alias that conflicts with a catalog ID for either request mode" do
    create(:llm_model, model_id: "latest", provider: "anthropic")
    fable = create(:llm_model, model_id: "claude-fable-5", provider: "anthropic")
    create(:llm_model_alias, alias_name: "latest", llm_model: fable, effective_from: 1.day.ago)
    [ true, false ].each do |explicit|
      expect(described_class.call(project:, model_id: "latest", explicit:)).not_to be_success
    end
  end

  it "resolves full-name aliases and rejects a conflicting bare target" do
    model = create(:llm_model, :openai)
    create(:llm_model_alias, alias_name: "openai/latest", llm_model: model, effective_from: 1.day.ago)
    expect(described_class.call(project:, model_id: "openai/latest", explicit: true).model).to eq(model)
    create(:llm_model, :openai, model_id: "latest")
    expect(described_class.call(project:, model_id: "openai/latest", explicit: true)).not_to be_success
  end

  it "applies reserved-family policy after resolving an alias" do
    astra = create(:llm_model, model_id: "gpt-6-astra", display_name: "GPT Astra", provider: "openai")
    create(:llm_model_alias, alias_name: "latest-openai", llm_model: astra)

    automatic = described_class.call(project: project, model_id: "latest-openai", explicit: false)
    explicit = described_class.call(project: project, model_id: "openai/latest-openai", explicit: true)

    expect(automatic.error).to include("explicit")
    expect(explicit.model).to eq(astra)
  end
end
