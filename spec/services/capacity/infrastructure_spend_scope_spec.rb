# frozen_string_literal: true

require "rails_helper"

RSpec.describe Capacity::InfrastructureSpend do
  let(:project) { create(:project) }
  let(:starts_at) { Time.utc(2026, 11, 28, 10) }
  let(:ends_at) { starts_at + 2.hours }

  before { allow(Rails.logger).to receive(:warn) }

  # @spec INFRA-SPEND-006
  it "does not evaluate retired rate metadata for already recorded cycles" do
    excluded = costed_run("retired")
    create(:execution_usage, agent_run: excluded,
      provisioned_at: excluded.provisioning_started_at, terminated_at: excluded.completed_at)
    costed_run(120)

    expect(spent_cents).to eq(120)
    expect(Rails.logger).not_to have_received(:warn)
  end

  # @spec INFRA-SPEND-006
  it "keeps missing-rate warnings and planned-host fallback for eligible cycles" do
    run = costed_run(nil)
    run.update_columns(container_host: nil,
      external_metadata: { "planned_container_host" => "remote-worker" })

    expect(spent_cents).to eq(0)
    expect(Rails.logger).to have_received(:warn).with(
      message: "capacity.infrastructure_spend_rate_missing",
      agent_run_id: run.id, container_host: "remote-worker")
  end

  # @spec INFRA-SPEND-006
  it "still rejects invalid rates on eligible cycles" do
    costed_run("invalid")

    expect { spent_cents }.to raise_error(ActiveRecord::StatementInvalid, /invalid input syntax for type numeric/)
  end

  # @spec INFRA-SPEND-006
  it "does not read another tenant's rate metadata" do
    own_account = project.account
    costed_run(120)
    costed_run("private-invalid-rate", project: create(:project))

    TenantContext.with(own_account) { expect(spent_cents).to eq(120) }
    expect(Rails.logger).not_to have_received(:warn)
  end

  # @spec INFRA-SPEND-006
  it "warns once for every eligible missing-rate run across batch boundaries" do
    template = costed_run(120)
    attributes = template.attributes.except("id", "proxy_token").merge(
      "external_metadata" => { "planned_container_host" => "remote-worker" })
    inserted_ids = AgentRun.insert_all!(Array.new(1001) { attributes }, returning: %w[id]).rows.flatten
    warned_ids = []
    allow(Rails.logger).to receive(:warn) { |payload| warned_ids << payload.fetch(:agent_run_id) }

    expect(spent_cents).to eq(120)
    expect(warned_ids.sort).to eq(inserted_ids.sort)
  end

  def costed_run(rate, project: self.project)
    create(:agent_run, :completed, project: project,
      provisioning_started_at: starts_at, started_at: starts_at,
      completed_at: starts_at + 1.hour, container_host: "local",
      external_metadata: { "infrastructure_spend" => { "rate_cents_per_hour" => rate } })
  end

  def spent_cents
    described_class.spent_cents(project: project, starts_at: starts_at, ends_at: ends_at,
      scope_modifier: ->(scope) { scope.where(<<~SQL.squish) })
        NOT EXISTS (
          SELECT 1 FROM execution_usages
          WHERE execution_usages.agent_run_id = agent_runs.id
            AND execution_usages.provisioned_at >= agent_runs.provisioning_started_at
        )
      SQL
  end
end
