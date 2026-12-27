# frozen_string_literal: true

require "rails_helper"

# @spec FACET-CONFIDENCE-024
RSpec.describe FacetConfidence::CloseoutEvaluation::ReferenceCollection do
  let(:account) { create(:account) }
  let(:owner) { create(:user, :owner, account:) }
  let(:project) { create(:project, account:, created_by: owner, active: false) }
  let(:parent) { create(:issue, project:, github_number: 4323) }
  let(:collection) { create(:issue, project:, parent_issue: parent, github_number: 4662) }
  let!(:measurement) { create(:issue, project:, parent_issue: parent, github_number: 4661) }
  let(:measurement_dependency) { create(:issue_dependency, issue: measurement, depends_on_issue: collection) }

  def ready_status
    instance_double(Issues::CloseoutStatus::Result, blockers: [])
  end

  def circular_parent_status
    measurement_dependency
    blocker = Issues::CloseoutStatus::Blocker.new(code: :open_native_children, message: "collection and measurement remain open",
      evidence: { "children" => [ { "id" => collection.id }, { "id" => measurement.id } ] }, recovery: "complete work")
    instance_double(Issues::CloseoutStatus::Result, blockers: [ blocker ])
  end

  def typed_escalation_blocker(notification)
    Issues::CloseoutStatus::Blocker.new(code: :human_prerequisite_notification, message: "start collection",
      evidence: { "notifications" => [ { "notification_id" => notification.id, "metadata" => notification.metadata } ] },
      recovery: "start collection")
  end

  def typed_notification
    create(:notification, :error, account:, subject: collection,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      metadata: { "workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW,
        "prerequisites" => [ { "identity" => "reference", "kind" => "human",
          "workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW,
          "source_issue_number" => parent.github_number, "source_revision" => "parent-revision" } ] })
  end

  it "collects the typed child corpus while parent measurement remains unfinished" do
    typed_notification
    allow(Issues::CloseoutStatus).to receive(:call).with(parent).and_return(circular_parent_status)
    allow(Issues::CloseoutStatus).to receive(:call).with(collection).and_return(ready_status)

    result = described_class.call(project:, issue: parent, actor: owner)

    expect(result).to be_success
    expect(result.collection_issue).to eq(collection)
    expect(result.evaluation).to have_attributes(issue: parent, collection_issue: collection,
      collection_prerequisite_identity: "reference", created_by: owner)
    expect(measurement.reload.github_state).to eq("open")
  end

  it "collects through parent dependency edges to the collection cycle" do
    notification = typed_notification
    create(:issue_dependency, issue: parent, depends_on_issue: collection)
    create(:issue_dependency, issue: parent, depends_on_issue: measurement)
    measurement_dependency
    parent_status = Issues::CloseoutStatus.call(parent)
    expect(parent_status.blockers.map(&:code)).to include(:unmet_prerequisites, :open_native_children)
    allow(Issues::CloseoutStatus).to receive(:call).with(parent).and_return(parent_status)
    allow(Issues::CloseoutStatus).to receive(:call).with(collection).and_return(ready_status)

    result = described_class.call(project:, issue: parent, actor: owner)

    expect(result).to be_success
    expect(result.evaluation.collection_issue).to eq(collection)
    expect(notification.reload).to be_active
  end

  it "does not let the typed parent escalation block its own collection" do
    notification = typed_notification
    status = instance_double(Issues::CloseoutStatus::Result,
      blockers: [ circular_parent_status.blockers.sole, typed_escalation_blocker(notification) ])
    allow(Issues::CloseoutStatus).to receive(:call).with(parent).and_return(status)
    allow(Issues::CloseoutStatus).to receive(:call).with(collection).and_return(ready_status)

    expect(described_class.call(project:, issue: parent, actor: owner)).to be_success
  end

  it "binds a pristine existing generation to its collection owner before resuming" do
    existing = FacetConfidence::CloseoutEvaluation::Start.call(
      project:, issue: parent, actor: owner, status: ready_status
    ).evaluation
    typed_notification
    allow(Issues::CloseoutStatus).to receive(:call).with(parent).and_return(circular_parent_status)
    allow(Issues::CloseoutStatus).to receive(:call).with(collection).and_return(ready_status)

    result = described_class.call(project:, issue: parent, actor: owner)

    expect(result).to be_success
    expect(result.resumed).to be(true)
    expect(result.evaluation).to eq(existing)
    expect(existing.reload.collection_issue).to eq(collection)
    expect(existing.collection_prerequisite_identity).to eq("reference")
  end

  it "refuses to resume a generation bound to a different collection owner" do
    old_collection = create(:issue, project:, parent_issue: parent, github_number: 4660)
    old_notification = create(:notification, :error, account:, subject: old_collection,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      metadata: { "prerequisites" => [ { "identity" => "old-reference",
        "workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW,
        "source_issue_number" => parent.github_number } ] })
    allow(Issues::CloseoutStatus).to receive(:call).with(parent).and_return(ready_status)
    allow(Issues::CloseoutStatus).to receive(:call).with(old_collection).and_return(ready_status)
    existing = described_class.call(project:, issue: parent, actor: owner).evaluation
    old_notification.update!(resolved_at: Time.current)
    typed_notification
    allow(Issues::CloseoutStatus).to receive(:call).with(parent).and_return(circular_parent_status)
    allow(Issues::CloseoutStatus).to receive(:call).with(collection).and_return(ready_status)

    result = described_class.call(project:, issue: parent, actor: owner)

    expect(result).not_to be_success
    expect(result.error).to include("different reference collection prerequisite")
    expect(existing.reload.collection_issue).to eq(old_collection)
  end

  it "reports the absence of a typed collection target as structured state" do
    result = described_class.call(project:, issue: parent, actor: owner)

    expect(result).to be_no_target
  end

  it "resolves a released typed child notification through its source history" do
    notification = typed_notification
    notification.update!(resolved_at: Time.current,
      metadata: notification.metadata.merge("released_by" => "facet_confidence_evaluation"))

    expect(described_class.source_for(project:, issue: collection)).to eq(parent)
  end

  it "finds a collection target from an already-resolved source issue" do
    typed_notification

    target = described_class.collection_target_for(project:, issue: parent)

    expect(target).to have_attributes(issue: collection, prerequisite_identity: "reference")
  end

  it "does not choose arbitrarily between typed collection occurrences" do
    notification = typed_notification
    duplicate = notification.metadata.fetch("prerequisites").sole.merge("identity" => "another-reference")
    notification.update!(metadata: notification.metadata.merge("prerequisites" => [ notification.metadata.fetch("prerequisites").sole, duplicate ]))

    expect(described_class.call(project:, issue: parent, actor: owner)).to be_no_target
  end

  it "keeps an unrelated blocker on the parent closeout" do
    typed_notification
    parent_blocker = Issues::CloseoutStatus::Blocker.new(code: :operator_pause, message: "parent human hold", evidence: {}, recovery: "decide")
    allow(Issues::CloseoutStatus).to receive(:call).with(parent)
      .and_return(instance_double(Issues::CloseoutStatus::Result, blockers: [ parent_blocker ]))
    allow(Issues::CloseoutStatus).to receive(:call).with(collection).and_return(ready_status)

    result = described_class.call(project:, issue: parent, actor: owner)

    expect(result).not_to be_success
    expect(result.error).to include("parent human hold")
  end

  it "keeps an unrelated child on the parent closeout" do
    typed_notification
    unrelated_child = create(:issue, project:, parent_issue: parent, github_number: 4663)
    blocker = Issues::CloseoutStatus::Blocker.new(code: :open_native_children, message: "unrelated child remains open",
      evidence: { "children" => [ { "id" => collection.id }, { "id" => measurement.id }, { "id" => unrelated_child.id } ] }, recovery: "complete work")
    allow(Issues::CloseoutStatus).to receive(:call).with(parent)
      .and_return(instance_double(Issues::CloseoutStatus::Result, blockers: [ blocker ]))
    allow(Issues::CloseoutStatus).to receive(:call).with(collection).and_return(ready_status)

    result = described_class.call(project:, issue: parent, actor: owner)

    expect(result).not_to be_success
    expect(result.error).to include("unrelated child remains open")
  end

  it "finds a typed collection occurrence on a mixed prerequisite notification" do
    notification = typed_notification
    notification.update!(metadata: { "prerequisites" => [
      notification.metadata.fetch("prerequisites").sole,
      { "identity" => "generic", "criterion" => "Attach run log", "source_issue_number" => parent.github_number }
    ] })
    allow(Issues::CloseoutStatus).to receive(:call).with(parent).and_return(circular_parent_status)
    allow(Issues::CloseoutStatus).to receive(:call).with(collection).and_return(ready_status)

    result = described_class.call(project:, issue: parent, actor: owner)

    expect(result).to be_success
    expect(result.collection_issue).to eq(collection)
  end

  it "resumes the parent collection through a mixed child notification" do
    notification = typed_notification
    notification.update!(metadata: { "prerequisites" => [
      notification.metadata.fetch("prerequisites").sole,
      { "identity" => "generic", "criterion" => "Attach run log", "source_issue_number" => parent.github_number }
    ] })
    allow(Issues::CloseoutStatus).to receive(:call).with(parent).and_return(circular_parent_status)
    allow(Issues::CloseoutStatus).to receive(:call).with(collection).and_return(ready_status)
    existing = described_class.call(project:, issue: parent, actor: owner).evaluation

    result = described_class.call(project:, issue: collection, actor: owner)

    expect(result).to be_success
    expect(result.evaluation).to eq(existing)
    expect(collection.facet_confidence_evaluations).to be_empty
  end

  it "rejects ambiguous typed sources in a mixed child notification" do
    notification = typed_notification
    occurrence = notification.metadata.fetch("prerequisites").sole
    notification.update!(metadata: { "prerequisites" => [ occurrence,
      occurrence.merge("identity" => "other-reference", "source_issue_number" => measurement.github_number),
      { "identity" => "generic", "criterion" => "Attach run log" }
    ] })

    expect(described_class.source_for(project:, issue: collection)).to be_nil
  end

  it "retains the ordinary source for generic-only notification history" do
    notification = typed_notification
    notification.update!(metadata: { "prerequisites" => [
      { "identity" => "generic", "criterion" => "Attach run log", "source_issue_number" => parent.github_number }
    ] })

    expect(described_class.source_for(project:, issue: collection)).to eq(collection)
  end

  it "rejects malformed source numbers when selecting a parent collection target" do
    notification = typed_notification
    occurrence = notification.metadata.fetch("prerequisites").sole.merge("source_issue_number" => "#{parent.github_number}junk")
    notification.update!(metadata: notification.metadata.merge("prerequisites" => [ occurrence ]))
    allow(Issues::CloseoutStatus).to receive(:call).with(parent).and_return(circular_parent_status)
    allow(Issues::CloseoutStatus).to receive(:call).with(collection).and_return(ready_status)

    expect(described_class.call(project:, issue: parent, actor: owner)).to be_no_target
  end

  it "ignores typed external occurrences that reconciliation cannot release" do
    notification = typed_notification
    occurrence = notification.metadata.fetch("prerequisites").sole.merge("kind" => "external")
    notification.update!(metadata: notification.metadata.merge("prerequisites" => [ occurrence ]))

    expect(described_class.call(project:, issue: parent, actor: owner)).to be_no_target
  end

  it "keeps an unrelated blocker on the owning collection work item" do
    typed_notification
    blocker = Issues::CloseoutStatus::Blocker.new(code: :operator_pause, message: "human hold", evidence: {}, recovery: "decide")
    allow(Issues::CloseoutStatus).to receive(:call).with(parent).and_return(circular_parent_status)
    allow(Issues::CloseoutStatus).to receive(:call).with(collection).and_return(instance_double(Issues::CloseoutStatus::Result, blockers: [ blocker ]))

    result = described_class.call(project:, issue: parent, actor: owner)

    expect(result).not_to be_success
    expect(result.error).to include("human hold")
  end
end
