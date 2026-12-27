# frozen_string_literal: true

require "rails_helper"

# @spec AUTO-MERGE-010 AUTO-MERGE-011 AUTO-MERGE-013 AUTO-MERGE-015
RSpec.describe ConflictRepairs::AssessScope do
  before { configure_llm_routing(project: agent_run.project) }
  after { Current.user = nil }

  let(:agent_run) { create(:agent_run, :running, custom_prompt: "Resolve the merge conflict without broadening the PR") }

  it "accepts a model-classified base import whose result differs from the integration base" do
    allow_assessment(approved: true, base_imported_paths: [ "app/shared.rb" ], repair_authored_paths: [])

    result = assess(
      pre_run_tree: { "app/shared.rb" => "blob-pre" },
      integration_base_tree: { "app/shared.rb" => "blob-base" },
      result_tree: { "app/shared.rb" => "blob-repair" },
      repair_files: [ file("app/shared.rb", patch: "@@ repair") ]
    )

    expect(result).to have_attributes(status: "approved", base_imported_paths: [ "app/shared.rb" ], repair_authored_paths: [])
  end

  it "does not make a small repair unavailable when verified main churn exceeds the inventory budget" do
    imports = Array.new(500) { |index| "docs/import-#{index}-#{'x' * 80}.md" }
    pre_run_tree = {}
    integration_base_tree = imports.to_h { |path| [ path, "base-#{path}" ] }.merge("app/repair.rb" => "base-repair")
    result_tree = integration_base_tree.merge("app/repair.rb" => "repair-blob")
    allow_assessment(approved: true, base_imported_paths: [], repair_authored_paths: [ "app/repair.rb" ])

    result = assess(pre_run_tree:, integration_base_tree:, result_tree:,
      repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

    expect(result).to have_attributes(status: "approved", base_imported_paths: imports.sort,
      repair_authored_paths: [ "app/repair.rb" ])
  end

  it "requires classification for a path absent from both integration and result trees" do
    allow_assessment(approved: true, base_imported_paths: [ "app/old.rb" ], repair_authored_paths: [])

    result = assess(pre_run_tree: { "app/old.rb" => "old" }, integration_base_tree: { "app/new.rb" => "new" },
      result_tree: { "app/new.rb" => "new" }, repair_files: [])

    expect(result).to have_attributes(status: "approved", base_imported_paths: [ "app/new.rb", "app/old.rb" ], repair_authored_paths: [])
  end

  it "fails closed when the repair-side comparison reaches GitHub's file cap" do
    repair_files = Array.new(described_class::MAX_COMPARE_FILES) { |index| file("app/#{index}.rb") }
    expect(AgentHarness.conductor).not_to receive(:execute_direct)

    result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: {}, repair_files:)

    expect(result).to have_attributes(status: "unavailable", explanation: "Repair comparison may be truncated",
      failure_category: "deterministic_incomplete")
  end

  it "fails closed when repair-side path evidence cannot fit the bounded budget" do
    paths = Array.new(200) { |index| "app/generated/widget_#{index}.rb" }
    expect(AgentHarness.conductor).not_to receive(:execute_direct)

    result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: paths.to_h { |path| [ path, path ] },
      repair_files: paths.map { |path| file(path, patch: "+#{'y' * 500}") })

    expect(result).to have_attributes(status: "unavailable", failure_category: "deterministic_incomplete")
    expect(result.explanation).to include("input evidence was incomplete")
  end

  it "rejects malformed and incomplete classifications" do
    allow_assessment(approved: true, base_imported_paths: [], repair_authored_paths: [])

    result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
      repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

    expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment returned an invalid response")
  end

  it "rejects a repair-authored claim for a mechanically verified base import" do
    allow_assessment(approved: true, base_imported_paths: [], repair_authored_paths: [ "app/import.rb" ])

    result = assess(pre_run_tree: {}, integration_base_tree: { "app/import.rb" => "base" },
      result_tree: { "app/import.rb" => "base" }, repair_files: [])

    expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment returned an invalid response")
  end

  it "rejects a base-import claim outside the tree-derived base-import range" do
    allow_assessment(approved: true, base_imported_paths: [ "app/repair.rb" ], repair_authored_paths: [])

    result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
      repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

    expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment returned an invalid response")
  end

  [ nil, "app/repair.rb", [ nil ], [ "" ], [ false ], [ 123 ], [ {} ] ].each do |malformed|
    it "rejects malformed base-import paths #{malformed.inspect}" do
      allow_assessment(approved: true, base_imported_paths: malformed, repair_authored_paths: [ "app/repair.rb" ])

      result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
        repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

      expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment returned an invalid response")
    end
  end

  it "rejects malformed JSON from the harness" do
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response("not JSON"))

    result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
      repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

    expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment returned an invalid response")
  end

  it "rejects a non-boolean approval value" do
    output = { approved: "true", explanation: "Assessment explanation", base_imported_paths: [], repair_authored_paths: [ "app/repair.rb" ] }.to_json
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response(output))

    result = assess(pre_run_tree: {}, integration_base_tree: {}, result_tree: { "app/repair.rb" => "repair" },
      repair_files: [ file("app/repair.rb", patch: "@@ repair") ])

    expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment returned an invalid response")
  end

  it "refuses to call the harness when the enclosing budget is exhausted" do
    expect(AgentHarness.conductor).not_to receive(:execute_direct)

    result = described_class.call(agent_run:, repair_comparison: { files: [] }, pre_run_tree: {}, integration_base_tree: {},
      result_tree: {}, timeout: 0)

    expect(result).to have_attributes(status: "unavailable", explanation: "Scope assessment exceeded the enclosing activity deadline")
  end

  def assess(pre_run_tree:, integration_base_tree:, result_tree:, repair_files:)
    described_class.call(agent_run:, repair_comparison: { files: repair_files }, pre_run_tree:, integration_base_tree:, result_tree:)
  end

  def allow_assessment(approved:, base_imported_paths:, repair_authored_paths:)
    output = { approved:, explanation: "Assessment explanation", base_imported_paths:, repair_authored_paths: }.to_json
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(response(output))
  end

  def response(output)
    instance_double(AgentHarness::Response, success?: true, output:)
  end

  def file(filename, patch: nil)
    { filename:, patch:, status: "modified", additions: 1, deletions: 1 }
  end
end
