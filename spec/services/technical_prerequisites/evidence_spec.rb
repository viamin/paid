# frozen_string_literal: true

require "rails_helper"

RSpec.describe TechnicalPrerequisites::Evidence do
  include_context "with stable project"

  let(:issue) { create(:issue, project:) }
  let(:validation) do
    create(:agent_run, :queued, project:, issue:, synthetic: true,
      goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL, base_commit_sha: "a" * 40,
      reconciliation: { "unrelated" => "retained" },
      external_metadata: { TechnicalPrerequisites::RECIPE_KEY => {
        "source_kind" => "project_revision", "criterion" => "Reviewed fixture behavior"
      } })
  end
  let(:record) do
    { "status" => "completed", "requested_checkout" => "a" * 40, "checkout" => "a" * 40,
      "criterion" => "Reviewed fixture behavior", "native" => { "exit_code" => 0, "stdout" => "fixture passed" },
      "cleanup" => { "completed" => true } }
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "makes a project-revision result canonical without inventing a source run" do
    validation
    revision = PartialCloseouts::Assessment.source_revision_for(issue)

    expect { described_class.record!(agent_run: validation, record:) }.not_to change(AgentRun, :count)

    expect(described_class.records_for(issue)).to contain_exactly(record.merge(
      "validation_run_id" => validation.id, "source_kind" => "project_revision"))
    expect(validation.reload.reconciliation.fetch("unrelated")).to eq("retained")
    expect(PartialCloseouts::Assessment.source_revision_for(issue)).not_to eq(revision)
    expect(record).not_to have_key("source_kind")
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "retains distinct project validation observations on their own runs" do
    described_class.record!(agent_run: validation, record:)
    validation.update!(status: "completed", completed_at: Time.current)
    original = validation.reload.reconciliation.deep_dup
    successor = create(:agent_run, :queued, project:, issue:, synthetic: true,
      goal: validation.goal, base_commit_sha: "b" * 40, external_metadata: validation.external_metadata)

    described_class.record!(agent_run: successor,
      record: record.merge("requested_checkout" => "b" * 40, "checkout" => "b" * 40))

    expect(described_class.records_for(issue).map { |item| item.fetch("validation_run_id") })
      .to eq([ validation.id, successor.id ])
    expect(validation.reload.reconciliation).to eq(original)
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "does not reinterpret an ambiguous project revision as originating delivery evidence" do
    source = create(:agent_run, :completed, project:, issue:)
    metadata = validation.external_metadata.deep_dup
    metadata.fetch(TechnicalPrerequisites::RECIPE_KEY)["source_run_id"] = source.id
    validation.update!(external_metadata: metadata)

    described_class.record!(agent_run: validation, record:)

    expect(described_class.records_for(issue)).to be_empty
    expect(source.reload.reconciliation).not_to have_key(described_class::RECONCILIATION_KEY)
  end

  [ { synthetic: false }, { goal: "create_pr" } ].each do |attributes|
    # @spec PARTIAL-CLOSEOUT-067
    it "refuses project-revision projection for #{attributes}" do
      validation.update_columns(attributes)

      described_class.record!(agent_run: validation.reload, record:)

      expect(described_class.records_for(issue)).to be_empty
    end
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "refuses project-revision evidence assigned to another project's issue" do
    other_project = create(:project, account: project.account)
    other_issue = create(:issue, project: other_project)
    validation.update_columns(issue_id: other_issue.id)

    described_class.record!(agent_run: validation.reload, record:)

    expect(described_class.records_for(other_issue)).to be_empty
    expect(described_class.records_for(issue)).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "does not project an unrecognized source kind onto the validation run" do
    validation.update!(external_metadata: { TechnicalPrerequisites::RECIPE_KEY => { "source_kind" => "unknown" } })

    described_class.record!(agent_run: validation, record:)

    expect(described_class.records_for(issue)).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-032
  it "preserves the originating-run projection for existing validations" do
    source = create(:agent_run, :completed, project:, issue:)
    validation.update!(external_metadata: { TechnicalPrerequisites::RECIPE_KEY => { "source_run_id" => source.id } })

    described_class.record!(agent_run: validation, record:)

    expect(described_class.records_for(issue)).to contain_exactly(record.merge("validation_run_id" => validation.id))
    expect(validation.reload.reconciliation).not_to have_key(described_class::RECONCILIATION_KEY)
  end
end
