# frozen_string_literal: true

require "rails_helper"

RSpec.describe PullRequests::EmptyRepairReconciliation do
  let(:project) { create(:project) }
  let(:source_issue) { create(:issue, project:) }
  let(:pull_request) { create(:issue, :pull_request, project:, parent_issue: source_issue, github_state: "open", github_number: 42) }
  let(:agent_run) { create(:agent_run, :completed, project:, issue: pull_request, source_pull_request_number: 42) }
  let(:client) { instance_double(GithubClient) }
  let(:base) { "a" * 40 }
  let(:head) { "b" * 40 }
  let(:files) { [] }

  before do
    allow(client).to receive(:pull_request_ref_oids).with(project.full_name, 42, named_base: true)
      .and_return({ base:, head: })
    allow(client).to receive(:detailed_pull_request_files)
      .with(project.full_name, 42, base_sha: base, head_sha: head).and_return(files)
    allow(PartialCloseouts::Assessment).to receive(:call).with(source_issue)
      .and_return(instance_double(PartialCloseouts::Assessment::Result, assessment: {}))
    allow(PartialCloseouts::SourceClosureDisposition).to receive(:call).and_return("disposition" => "track")
  end

  it "records a withdrawn outcome for an introduced-then-reverted repair without claiming source delivery" do # @spec FOCUSED-RUN-008
    result = described_class.call(pull_request:, agent_run:, client:)

    expect(result).to have_attributes(outcome: :withdrawn, base_sha: base, head_sha: head)
  end

  it "supports no-change closeout only when the existing semantic source assessment is current and satisfied" do # @spec FOCUSED-RUN-008
    allow(PartialCloseouts::SourceClosureDisposition).to receive(:call).and_return("disposition" => "close")

    expect(described_class.call(pull_request:, agent_run:, client:).outcome).to eq(:already_represented)
  end

  it "does not classify unavailable comparison evidence as empty" do # @spec FOCUSED-RUN-008
    allow(client).to receive(:detailed_pull_request_files).and_raise(GithubClient::IncompleteComparisonError)

    expect(described_class.call(pull_request:, agent_run:, client:).outcome).to eq(:comparison_unavailable)
  end

  it "rejects comparison evidence when the detailed read observes moved refs" do # @spec FOCUSED-RUN-008
    allow(client).to receive(:detailed_pull_request_files).and_raise(GithubClient::ComparisonMovedError)

    expect(described_class.call(pull_request:, agent_run:, client:).outcome).to eq(:comparison_moved)
  end

  it "does not reconcile while another active owner is repairing the same PR" do # @spec FOCUSED-RUN-008
    create(:agent_run, :running, project:, issue: pull_request, source_pull_request_number: 42)

    expect(described_class.call(pull_request:, agent_run:, client:).outcome).to eq(:active_owner)
    expect(client).not_to have_received(:detailed_pull_request_files)
  end

  it "refuses reconciliation when an owner starts while source acceptance is assessed" do # @spec FOCUSED-RUN-008
    allow(PartialCloseouts::SourceClosureDisposition).to receive(:call) do
      create(:agent_run, :running, project:, issue: pull_request, source_pull_request_number: 42)
      { "disposition" => "track" }
    end

    expect(described_class.record!(pull_request:, agent_run:, client:).outcome).to eq(:active_owner)
    expect(agent_run.reload.reconciliation.dig("empty_repair_reconciliation", "outcome")).to eq("active_owner")
  end

  it "does not record available non-empty comparison evidence as unavailable" do # @spec FOCUSED-RUN-008
    allow(client).to receive(:detailed_pull_request_files).and_return([ { filename: "app/models/issue.rb" } ])

    expect(described_class.call(pull_request:, agent_run:, client:).outcome).to eq(:not_applicable)
    expect(PartialCloseouts::SourceClosureDisposition).not_to have_received(:call)
  end

  it "is repeatable without creating another repair owner or source-closure claim" do # @spec FOCUSED-RUN-008
    first = described_class.call(pull_request:, agent_run:, client:)
    second = described_class.call(pull_request:, agent_run:, client:)

    expect(second).to eq(first)
    expect(PartialCloseouts::SourceClosureDisposition).to have_received(:call).twice
  end
end
