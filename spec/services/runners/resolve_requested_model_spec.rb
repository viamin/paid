# frozen_string_literal: true

require "rails_helper"

# @spec RUNNER-FALLBACK-022
RSpec.describe Runners::ResolveRequestedModel do
  let(:project) { create(:project) }
  let(:runner) { create(:runner, runner_key: "claude", auth_type: "api_key") }

  it "does not substitute a tier-equivalent model when the requested model is incompatible" do
    model = create(:llm_model, model_id: "gpt-6-astra", display_name: "GPT Astra", provider: "openai")

    result = described_class.call(runner: runner, project: project, model_id: model.model_id)

    expect(result).to be_failure
    expect(result.error_type).to eq(:incompatible)
  end
end
