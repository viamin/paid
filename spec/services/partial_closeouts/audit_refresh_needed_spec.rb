# frozen_string_literal: true

require "rails_helper"

# @spec PARTIAL-CLOSEOUT-066
RSpec.describe PartialCloseouts::AuditRefreshNeeded do
  let(:issue) { create(:issue) }

  def record_assessment(keys)
    run = create(:agent_run, :completed, project: issue.project, issue:, goal: "analyze_issue")
    intent = PartialCloseouts::Assessment.intent_revision_for(issue)
    inventory = keys.map do |criterion|
      { "id" => PartialCloseouts::Assessment.inventory_id(issue:, intent_revision: intent, criterion:), "criterion" => criterion }
    end
    run.update!(reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue), "intent_revision" => intent,
      "criterion_inventory" => inventory, "criterion_inventory_source_revision" => intent,
      "criteria" => keys.map { |criterion| { "criterion" => criterion, "state" => "satisfied" } }, "gaps" => []
    } })
  end

  it "requests a bounded fresh audit when a current inventory lost a recorded obligation" do
    record_assessment([ "Native validation", "Publish the containing release" ])
    record_assessment([ "Native validation" ])

    expect(described_class.call(issue:)).to be(true)
  end

  it "does not request another audit solely because complete history exists" do
    record_assessment([ "Native validation" ])
    record_assessment([ "Native validation", "Publish the containing release" ])

    expect(described_class.call(issue:)).to be(false)
  end
end
