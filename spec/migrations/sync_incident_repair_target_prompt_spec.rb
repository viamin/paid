# frozen_string_literal: true

require "rails_helper"

require Rails.root.glob("db/migrate/*_sync_incident_repair_target_prompt.rb").sole

RSpec.describe SyncIncidentRepairTargetPrompt, :aggregate_failures do
  let(:migration) { described_class.new }

  before do
    TenantContext.with_system_access do
      Prompt.unscoped.where(slug: described_class::PROMPT_SLUG).destroy_all
    end
  end

  # @spec EXCEPTION-NOTIFY-005
  it "syncs the incident repair target template for an existing prompt" do
    prompt = create(:prompt, :global, slug: described_class::PROMPT_SLUG, name: "Goal: Enhance Issue")

    expect { migration.up }.to change { prompt.reload.prompt_versions.count }.by(1)

    expect(prompt.current_version.template).to eq(described_class::TEMPLATE)
    expect(prompt.current_version.variables).to eq(described_class::VARIABLES)
    expect(prompt.current_version.template).to include('"repair_target"')
  end

  # @spec EXCEPTION-NOTIFY-005
  it "uses its frozen template instead of the live fallback" do
    prompt = create(:prompt, :global, slug: described_class::PROMPT_SLUG, name: "Goal: Enhance Issue")
    stub_const("Activities::RunAgentActivity::FALLBACK_ENHANCE_ISSUE_GOAL_PROMPT", "future template")

    migration.up

    expect(prompt.reload.current_version.template).to eq(described_class::TEMPLATE)
    expect(prompt.current_version.template).not_to eq("future template")
  end

  # @spec EXCEPTION-NOTIFY-005
  it "is idempotent when its snapshot is active" do
    prompt = create(:prompt, :global, slug: described_class::PROMPT_SLUG, name: "Goal: Enhance Issue")
    migration.up

    expect { migration.up }.not_to change { prompt.reload.prompt_versions.count }
  end
end
