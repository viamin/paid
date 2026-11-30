# frozen_string_literal: true

require "rails_helper"

RSpec.describe Development::PgHeroOverview::StateStore do
  let(:project) { create(:project) }
  let(:finding) do
    Development::PgHeroOverview::Finding.new(type: :connection_pressure,
      key: "connection_pressure", title: "Connection pressure", observed: { total_connections: 630 },
      observed_at: Time.current, database: "primary", persistence_required: true, category: :connections)
  end

  # @spec RAILS-CONTROL-PLANE-028
  it "uses its supplied scan clock for both continuity and stale gaps" do
    clock = 7.days.ago
    store = described_class.new(project: project, now: -> { clock })
    expect(store.record([ finding ]).fetch(finding.key).consecutive_observations).to eq(1)

    clock += 1.minute
    expect(store.record([ finding ]).fetch(finding.key).consecutive_observations).to eq(2)

    clock += PgHeroOverviewFinding::STALE_AFTER + 1.second
    row = store.record([ finding ]).fetch(finding.key)
    expect(row.consecutive_observations).to eq(1)
    expect(row.last_seen_at.to_i).to eq(clock.to_i)
  end
end
