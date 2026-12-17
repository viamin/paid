# frozen_string_literal: true

require "rails_helper"

RSpec.configuration.fail_if_no_examples = true

RSpec.describe Llm::AnalyzePartialCloseout do
  let(:project) { create(:project) }
  let(:obligations) { [ "Retain native contract evidence", "Retain release evidence" ] }
  let(:issue) { create(:issue, project:, body: "## Acceptance\n" + obligations.map { |key| "- #{key}" }.join("\n")) }
  let(:agent_run) { create(:agent_run, :completed, project:, issue:, goal: "analyze_issue") }
  let(:service) { described_class.new(agent_run:) }

  def record_inventory(keys)
    revision = PartialCloseouts::Assessment.intent_revision_for(issue)
    inventory = keys.map do |key|
      { "id" => PartialCloseouts::Assessment.inventory_id(issue:, intent_revision: revision, criterion: key), "criterion" => key }
    end
    create(:agent_run, :completed, project:, issue:, goal: "analyze_issue", reconciliation: { "assessment" => {
      "intent_revision" => revision, "criterion_inventory_source_revision" => revision,
      "criterion_inventory" => inventory,
      "criteria" => keys.map { |key| { "criterion" => key, "state" => "unknown" } }
    } })
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "retains obligations from equal-sized recorded scopes for unchanged intent" do
    record_inventory(obligations.first(1))
    record_inventory(obligations.last(1))

    expect(service.send(:valid_inventory_payload?, "criteria" => obligations.last(1))).to be(false)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "accepts an unchanged complete recorded scope as a control" do
    record_inventory(obligations)

    expect(service.send(:valid_inventory_payload?, "criteria" => obligations)).to be(true)
  end

  context "when recorded identities together exceed the extraction limit" do
    let(:obligations) { Array.new(PartialCloseouts::Reconcile::MAX_GAPS + 1) { |index| "Preserve obligation #{index}" } }

    # @spec PARTIAL-CLOSEOUT-066
    it "rejects the widest single inventory when it omits another recorded obligation" do
      record_inventory(obligations[0...-1])
      record_inventory(obligations.last(1))

      expect(service.send(:valid_inventory_payload?, "criteria" => obligations[0...-1])).to be(false)
    end
  end
end
