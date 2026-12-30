# frozen_string_literal: true

require "rails_helper"
require_relative "../../../scripts/inbox/measure_partial_closeout_lane"

RSpec.describe Script::InboxMeasurement::MeasurePartialCloseoutLane do
  let(:output) { StringIO.new }
  let(:benchmark) { described_class.new(output:) }

  def fixture_counts
    TenantContext.with_system_access { [ Account, User, Project, Issue ].map(&:count) }
  end

  # @spec PARTIAL-CLOSEOUT-076
  it "prints the four scenarios without retaining benchmark fixtures" do
    allow(benchmark).to receive_messages(measure_call: {}, eligibility_sql_report: {})
    expect { benchmark.call }.not_to change { fixture_counts }
    expect(JSON.parse(output.string).fetch("scenarios").pluck("projects")).to eq([ 1, 5, 10, 20 ])
  end

  # @spec PARTIAL-CLOSEOUT-076
  it "rolls back the account and partial fixtures if measurement fails" do
    allow(benchmark).to receive(:measure_call).and_raise("measurement failed")
    expect do
      expect { benchmark.call }.to raise_error("measurement failed")
    end.not_to change { fixture_counts }
    expect(output.string).to be_empty
  end
end
