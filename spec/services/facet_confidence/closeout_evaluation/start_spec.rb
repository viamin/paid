# frozen_string_literal: true

require "rails_helper"

# Starting the persisted facet-confidence closeout evaluation from the
# partial-closeout Inbox entry point: one evaluation per originating closeout,
# pinned to the shipped frozen corpus, and blocked while the closeout records
# unresolved blockers.
# @spec FACET-CONFIDENCE-020 @spec FACET-CONFIDENCE-022
RSpec.describe FacetConfidence::CloseoutEvaluation::Start do
  let(:account) { create(:account) }
  let(:owner) { create(:user, :owner, account: account) }
  let(:project) { create(:project, account: account, created_by: owner, active: false) }
  let(:issue) { create(:issue, project: project, github_number: 4323) }
  let(:corpus_path) { FacetConfidence::CloseoutEvaluationPacket::MANIFEST_PATH }
  let(:corpus_digest) { FacetConfidence::Corpus.new(path: corpus_path).content_digest }

  def ready_status
    instance_double(Issues::CloseoutStatus::Result, blockers: [])
  end

  def blocked_status
    blocker = Issues::CloseoutStatus::Blocker.new(code: :unmet_prerequisites, message: "#4316 is open",
      evidence: { "prerequisites" => [ "#4316" ] }, recovery: "Complete #4316, then refresh this closeout.")
    instance_double(Issues::CloseoutStatus::Result, blockers: [ blocker ])
  end

  it "starts one persisted evaluation pinned to the shipped frozen corpus identity" do
    result = described_class.call(project: project, issue: issue, actor: owner, status: ready_status)

    expect(result).to be_success
    expect(result.resumed).to be(false)
    expect(result.evaluation).to have_attributes(project: project, issue: issue, status: "labeling",
      corpus_path: corpus_path, corpus_digest: corpus_digest,
      corpus_version: "facet-confidence-corpus-v1", rubric_version: "facet-confidence-v1",
      model_version: "claude-sonnet-4-6", created_by: owner)
    expect(result.evaluation.corpus_case_ids).to include("FC-CORPUS-01", "FC-CORPUS-08")
  end

  it "records the originating closeout source revision" do
    assessment = instance_double(PartialCloseouts::Assessment::Result, source_revision: "intent-sha")
    allow(PartialCloseouts::Assessment).to receive(:call).with(issue).and_return(assessment)

    result = described_class.call(project: project, issue: issue, actor: owner, status: ready_status)

    expect(result.evaluation.source_revision).to eq("intent-sha")
  end

  it "resumes the same evaluation for the same corpus digest on repeated starts" do
    first = described_class.call(project: project, issue: issue, actor: owner, status: ready_status)
    second = described_class.call(project: project, issue: issue, actor: owner, status: ready_status)

    expect(second).to be_success
    expect(second.resumed).to be(true)
    expect(second.evaluation.id).to eq(first.evaluation.id)
    expect(issue.facet_confidence_evaluations.count).to eq(1)
  end

  it "does not retrospectively bind a generation after judgments were recorded" do
    existing = described_class.call(project: project, issue: issue, actor: owner, status: ready_status).evaluation
    FacetConfidenceEvaluationLabel.create!(facet_confidence_evaluation: existing, recorded_by: owner,
      case_id: existing.corpus_case_ids.first, state: "skipped", recorded_at: Time.current)
    collection_issue = create(:issue, project:, parent_issue: issue)

    result = described_class.call(project:, issue:, actor: owner, status: ready_status,
      collection_binding: described_class::CollectionBinding.new(issue: collection_issue, prerequisite_identity: "reference"))

    expect(result).not_to be_success
    expect(result.error).to include("already has collection activity")
    expect(existing.reload.collection_issue).to be_nil
  end

  it "does not retrospectively bind a frozen generation" do
    existing = described_class.call(project: project, issue: issue, actor: owner, status: ready_status).evaluation
    existing.update!(status: "frozen", labels_frozen_at: Time.current)
    collection_issue = create(:issue, project:, parent_issue: issue)

    result = described_class.call(project:, issue:, actor: owner, status: ready_status,
      collection_binding: described_class::CollectionBinding.new(issue: collection_issue, prerequisite_identity: "reference"))

    expect(result).not_to be_success
    expect(result.error).to include("cannot be assigned to a collection work item")
    expect(existing.reload.collection_issue).to be_nil
  end

  it "resumes an already-frozen evaluation while its recorded revision has not moved" do
    allow(PartialCloseouts::Assessment).to receive(:call).with(issue)
      .and_return(instance_double(PartialCloseouts::Assessment::Result, source_revision: "intent-sha"))
    first = described_class.call(project: project, issue: issue, actor: owner, status: ready_status)
    first.evaluation.update!(status: "frozen", labels_frozen_at: 1.hour.ago)

    second = described_class.call(project: project, issue: issue, actor: owner, status: ready_status)

    expect(second).to be_success
    expect(second.resumed).to be(true)
    expect(second.evaluation.id).to eq(first.evaluation.id)
    expect(issue.facet_confidence_evaluations.count).to eq(1)
  end

  # The stale reconciliation recovery route: a frozen report at a moved
  # revision must not strand the operator on the frozen row.
  it "starts a new evaluation generation when the recorded source revision changed" do # @spec FACET-CONFIDENCE-023
    allow(PartialCloseouts::Assessment).to receive(:call).with(issue)
      .and_return(instance_double(PartialCloseouts::Assessment::Result, source_revision: "intent-sha"))
    first = described_class.call(project: project, issue: issue, actor: owner, status: ready_status)
    first.evaluation.update!(status: "frozen", labels_frozen_at: 1.hour.ago)

    allow(PartialCloseouts::Assessment).to receive(:call).with(issue)
      .and_return(instance_double(PartialCloseouts::Assessment::Result, source_revision: "moved-sha"))
    second = described_class.call(project: project, issue: issue, actor: owner, status: ready_status)

    expect(second).to be_success
    expect(second.resumed).to be(false)
    expect(second.evaluation.id).not_to eq(first.evaluation.id)
    expect(second.evaluation.source_revision).to eq("moved-sha")
    expect(first.evaluation.reload).to be_frozen
    expect(issue.facet_confidence_evaluations.latest_first.map(&:source_revision)).to eq([ "moved-sha", "intent-sha" ])
  end

  it "refuses to start while the closeout records unresolved blockers" do
    result = described_class.call(project: project, issue: issue, actor: owner, status: blocked_status)

    expect(result).not_to be_success
    expect(result.error).to include("#4316 is open")
    expect(issue.facet_confidence_evaluations).to be_empty
  end

  it "starts through its typed Action Required escalation but keeps other blockers" do
    notification = create(:notification, :error, account:, subject: issue,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      title: "Independent evaluation needed", description: "Internal wording is not used by the Inbox presentation.",
      metadata: { "workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW })
    escalation = Issues::CloseoutStatus::Blocker.new(code: :human_prerequisite_notification,
      message: "The evaluation is waiting for an independent maintainer.",
      evidence: { "notifications" => [ { "notification_id" => notification.id, "metadata" => notification.metadata } ] },
      recovery: "Start evaluation.")
    unrelated = Issues::CloseoutStatus::Blocker.new(code: :unmet_prerequisites,
      message: "#4316 is open", evidence: {}, recovery: "Complete #4316.")

    result = described_class.call(project:, issue:, actor: owner,
      status: instance_double(Issues::CloseoutStatus::Result, blockers: [ escalation ]))

    expect(result).to be_success

    result = described_class.call(project:, issue:, actor: owner,
      status: instance_double(Issues::CloseoutStatus::Result, blockers: [ escalation, unrelated ]))

    expect(result).not_to be_success
    expect(result.error).to include("#4316 is open")
  end

  it "keeps a combined human-notification blocker when one notification is unrelated" do
    typed_notification = create(:notification, :error, account:, subject: issue,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      metadata: { "workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW })
    blocker = Issues::CloseoutStatus::Blocker.new(
      code: :human_prerequisite_notification,
      message: "Two human prerequisites remain.",
      evidence: { "notifications" => [
        { "notification_id" => typed_notification.id, "metadata" => typed_notification.metadata },
        { "notification_id" => 99_999, "metadata" => {} }
      ] },
      recovery: "Complete both prerequisites."
    )

    result = described_class.call(project:, issue:, actor: owner,
      status: instance_double(Issues::CloseoutStatus::Result, blockers: [ blocker ]))

    expect(result).not_to be_success
    expect(result.error).to include("Two human prerequisites remain.")
  end

  it "refuses an originating work item outside the project" do
    other_issue = create(:issue, project: create(:project, account: account, active: false), github_number: 99)

    result = described_class.call(project: project, issue: other_issue, actor: owner, status: ready_status)

    expect(result).not_to be_success
    expect(result.error).to include("must belong to this project")
    expect(other_issue.facet_confidence_evaluations).to be_empty
  end

  it "refuses an unauthenticated actor" do
    result = described_class.call(project: project, issue: issue, actor: nil, status: ready_status)

    expect(result).not_to be_success
    expect(issue.facet_confidence_evaluations).to be_empty
  end
end
