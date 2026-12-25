# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe PartialCloseouts::Reconcile do
  # @spec TEST-SUITE-011, TEST-SUITE-017
  include_context "with stable project"
  let(:parent) { create(:issue, :in_progress, project: project, github_state: "open") }
  let(:run) { create(:agent_run, :completed, project: project, issue: parent, pull_request_number: 99) }
  let(:client) { instance_double(GithubClient) }
  let(:updated_body) { [] }

  before do
    allow(project).to receive(:client).and_return(client)
    allow(client).to receive(:update_issue) { |_, _, body:| updated_body << body }
    allow(client).to receive(:issue) { OpenStruct.new(body: parent.body.to_s) }
  end

  # @spec NO-OUTPUT-ISSUE-007
  it "reuses an open owner and persists a blocking dependency" do
    owner = create(:issue, project: project, github_state: "open", paid_state: "new")

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "owner_issue_number" => owner.github_number } ]))

    expect(parent.issue_dependencies.find_by(depends_on_issue: owner)).to be_present
    expect(run.reload.reconciliation.fetch("status")).to eq("pending_sync")
    expect(run.reload.reconciliation.dig("sync_confirmation", "expected_body_digest")).to eq(Digest::SHA256.hexdigest(updated_body.sole))
    expect(client).to have_received(:update_issue).with(project.full_name, parent.github_number, body: a_string_including("Acceptance of ##{owner.github_number}"))
  end

  it "does not link an untrusted issue named as an owner by the assessment" do # @spec NO-OUTPUT-ISSUE-007
    project.update!(allowed_github_usernames: [ "trusted-author" ])
    untrusted = create(:issue, project:, github_state: "open", github_creator_login: "untrusted-author")
    created = OpenStruct.new(number: 444, html_url: "https://example.test/issues/444", id: 444,
      title: "Finish dispatch", body: "")
    trusted_owner = create(:issue, project:, github_number: 444, github_state: "open")
    allow(client).to receive(:create_issue).and_return(created)
    allow(Issues::UpsertFromGithub).to receive(:call).and_return(trusted_owner)

    described_class.call(agent_run: run, assessment: gaps([ {
      "criterion" => "dispatch", "owner_issue_number" => untrusted.github_number,
      "title" => "Finish dispatch"
    } ]))

    expect(parent.issue_dependencies.find_by(depends_on_issue: untrusted)).to be_nil
    expect(parent.issue_dependencies.find_by(depends_on_issue: trusted_owner)).to be_present
  end

  it "does not reuse an issue that is already waiting on the source" do # @spec NO-OUTPUT-ISSUE-007
    waiting_parent = create(:issue, project:, github_state: "open")
    create(:issue_dependency, issue: waiting_parent, depends_on_issue: parent)
    created = OpenStruct.new(number: 444, html_url: "https://example.test/issues/444", id: 444,
      title: "Finish dispatch", body: "")
    owner = create(:issue, project:, github_number: 444, github_state: "open")
    allow(client).to receive(:create_issue).and_return(created)
    allow(Issues::UpsertFromGithub).to receive(:call).and_return(owner)

    described_class.call(agent_run: run, assessment: gaps([ {
      "criterion" => "dispatch", "owner_issue_number" => waiting_parent.github_number,
      "title" => "Finish dispatch"
    } ]))

    expect(parent.issue_dependencies.find_by(depends_on_issue: waiting_parent)).to be_nil
    expect(parent.issue_dependencies.find_by(depends_on_issue: owner)).to be_present
  end

  it "does not reuse an issue whose dependency path already reaches the source" do # @spec NO-OUTPUT-ISSUE-007
    intermediary = create(:issue, project:, github_state: "open")
    waiting_owner = create(:issue, project:, github_state: "open")
    create(:issue_dependency, issue: waiting_owner, depends_on_issue: intermediary)
    create(:issue_dependency, issue: intermediary, depends_on_issue: parent)
    created = OpenStruct.new(number: 444, html_url: "https://example.test/issues/444", id: 444,
      title: "Finish dispatch", body: "")
    owner = create(:issue, project:, github_number: 444, github_state: "open")
    allow(client).to receive(:create_issue).and_return(created)
    allow(Issues::UpsertFromGithub).to receive(:call).and_return(owner)

    described_class.call(agent_run: run, assessment: gaps([ {
      "criterion" => "dispatch", "owner_issue_number" => waiting_owner.github_number,
      "title" => "Finish dispatch"
    } ]))

    expect(parent.issue_dependencies.find_by(depends_on_issue: waiting_owner)).to be_nil
    expect(parent.issue_dependencies.find_by(depends_on_issue: owner)).to be_present
  end

  it "retains source-owned work without filing a duplicate child" do # @spec NO-OUTPUT-ISSUE-007
    allow(client).to receive(:create_issue)
    described_class.call(agent_run: run, assessment: gaps([ {
      "criterion" => "Run browser navigation specs", "kind" => "agent", "retain_on_source" => true
    } ]))

    expect(client).not_to have_received(:create_issue)
    expect(parent.reload.issue_dependencies).to be_empty
    expect(run.reload.reconciliation.dig("gaps", "0", "status")).to eq("source_owned")
  end

  it "creates a separate owner when source retention is explicitly false" do # @spec NO-OUTPUT-ISSUE-007
    created = OpenStruct.new(number: 445, html_url: "https://example.test/issues/445", id: 445,
      title: "Ship feature", body: "")
    allow(client).to receive(:create_issue).and_return(created)
    allow(Issues::UpsertFromGithub).to receive(:call).and_return(create(:issue, project:, github_number: 445))

    described_class.call(agent_run: run, assessment: gaps([ {
      "criterion" => "Ship feature", "kind" => "agent", "title" => "Ship feature", "retain_on_source" => false
    } ]))

    expect(client).to have_received(:create_issue).once
  end

  # @spec NO-OUTPUT-ISSUE-007
  it "does not let a closed historical issue satisfy an unimplemented gap" do
    create(:issue, project: project, github_state: "closed", paid_state: "completed")
    created = OpenStruct.new(number: 444, html_url: "https://example.test/issues/444", id: 444, title: "Finish dispatch", body: "")
    allow(client).to receive(:create_issue).and_return(created)
    allow(Issues::UpsertFromGithub).to receive(:call).and_return(create(:issue, project: project, github_number: 444))

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "title" => "Finish dispatch", "body" => "Wire dispatch" } ]))

    expect(client).to have_received(:create_issue).once
  end

  # @spec NO-OUTPUT-ISSUE-007
  it "routes a human prerequisite to its attributed evidence owner rather than the implementation child" do # @spec PARTIAL-CLOSEOUT-041
    evidence_owner = create(:issue, :in_progress, project:, github_number: 4662, github_state: "open")
    parent.update!(github_number: 4678)
    gap = human_gap("Independent RDR-070 reference judgments", source: evidence_owner)

    described_class.call(agent_run: run, assessment: gaps([ gap ]))

    notification = Notification.find_by!(subject: evidence_owner, blocking: true)
    expect(notification.metadata.fetch("prerequisites").sole).to include(
      "source_issue_number" => 4662, "owner_issue_number" => 4662,
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(evidence_owner),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(evidence_owner)
    )
    expect(Notification.where(subject: parent, blocking: true)).not_to exist
    expect(run.reload.reconciliation.fetch("status")).to eq("awaiting_operator")
  end

  # @spec PARTIAL-CLOSEOUT-041
  it "keeps the #4678, #4675, and #4790 child patterns out of Action Required while their RDR-070 owners remain actionable" do
    cases = [ [ 4678, 4662 ], [ 4675, 4661 ], [ 4790, 4323 ] ].map do |child_number, owner_number|
      child = create(:issue, :in_progress, project:, github_number: child_number, github_state: "open")
      owner = create(:issue, :in_progress, project:, github_number: owner_number, github_state: "open")
      child_run = create(:agent_run, :completed, project:, issue: child, pull_request_number: child_number + 100)
      [ child, owner, child_run ]
    end

    cases.each do |child, owner, child_run|
      described_class.call(agent_run: child_run, assessment: gaps([ human_gap("Independent RDR-070 judgment #{owner.github_number}", source: owner) ]))
      expect(Notification.where(subject: child, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)).not_to exist
      expect(Notification.find_by!(subject: owner, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)).to be_active
    end
  end

  it "merges prerequisites attributed by separate child runs onto the same evidence owner" do # @spec PARTIAL-CLOSEOUT-041
    evidence_owner = create(:issue, :in_progress, project:, github_state: "open")
    child_a = create(:issue, :in_progress, project:, github_state: "open")
    child_b = create(:issue, :in_progress, project:, github_state: "open")
    run_a = create(:agent_run, :completed, project:, issue: child_a, pull_request_number: 201)
    run_b = create(:agent_run, :completed, project:, issue: child_b, pull_request_number: 202)

    described_class.call(agent_run: run_a, assessment: gaps([ human_gap("Independent RDR-070 judgments", source: evidence_owner) ]))
    described_class.call(agent_run: run_b, assessment: gaps([
      human_gap("Accessibility sign-off", source: evidence_owner, next_step: "Record the sign-off.")
    ]))

    notification = Notification.find_by!(subject: evidence_owner, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
    occurrences = notification.metadata.fetch("prerequisites")
    expect(occurrences.map { |occurrence| occurrence.fetch("origin_agent_run_id") }).to contain_exactly(run_a.id, run_b.id)
    expect(notification.title).to eq("2 partial-closeout prerequisites need operator action")
    expect(notification.description).to include("Independent RDR-070 judgments: Run the pilot.")
    expect(notification.description).to include("Accessibility sign-off: Record the sign-off.")
    expect(run_a.reload.reconciliation.fetch("status")).to eq("awaiting_operator")
    expect(run_b.reload.reconciliation.fetch("status")).to eq("awaiting_operator")
  end

  it "replaces an earlier run's identical prerequisite with the fresh attribution" do # @spec PARTIAL-CLOSEOUT-041
    evidence_owner = create(:issue, :in_progress, project:, github_state: "open")
    earlier_run = create(:agent_run, :completed, project:, issue: parent, pull_request_number: 211)
    later_run = create(:agent_run, :completed, project:, issue: parent, pull_request_number: 212)
    gap = human_gap("Independent evaluation", source: evidence_owner)

    described_class.call(agent_run: earlier_run, assessment: gaps([ gap ]))
    described_class.call(agent_run: later_run, assessment: gaps([ gap ]))

    notification = Notification.find_by!(subject: evidence_owner, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
    occurrences = notification.metadata.fetch("prerequisites")
    expect(occurrences.size).to eq(1)
    expect(occurrences.sole).to include("origin_agent_run_id" => later_run.id)
    expect(notification.title).to eq("Independent evaluation needs operator action")
  end

  it "removes only this run's misplaced occurrence when another run still gates the same owner" do # @spec PARTIAL-CLOSEOUT-041
    evidence_owner = create(:issue, :in_progress, project:, github_number: 4662, github_state: "open")
    child = create(:issue, :in_progress, project:, github_state: "open")
    child_run = create(:agent_run, :completed, project:, issue: child, pull_request_number: 221)
    described_class.call(agent_run: run, assessment: gaps([ human_gap("Reference judgments") ]))
    parent_notification = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)

    described_class.call(agent_run: child_run, assessment: gaps([ human_gap("Accessibility sign-off", source: parent) ]))
    described_class.call(agent_run: AgentRun.find(run.id), assessment: gaps([ human_gap("Reference judgments", source: evidence_owner) ]))

    expect(parent_notification.reload).to be_active
    expect(parent_notification.metadata.fetch("prerequisites").sole).to include(
      "criterion" => "Accessibility sign-off", "origin_agent_run_id" => child_run.id)
    expect(parent_notification.description).to include("Accessibility sign-off")
    expect(parent_notification.description).not_to include("Reference judgments")
    expect(Notification.find_by!(subject: evidence_owner, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)).to be_active
    expect(child_run.reload.reconciliation.fetch("status")).to eq("awaiting_operator")
  end

  it "does not resurrect satisfied occurrences from a resolved owner notification" do # @spec PARTIAL-CLOSEOUT-041
    evidence_owner = create(:issue, :in_progress, project:, github_state: "open")
    earlier_run = create(:agent_run, :completed, project:, issue: parent, pull_request_number: 231)
    described_class.call(agent_run: earlier_run, assessment: gaps([ human_gap("Reference judgments", source: evidence_owner) ]))
    notification = Notification.find_by!(subject: evidence_owner, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
    notification.update!(resolved_at: Time.current, metadata: notification.metadata.merge(
      "released_by" => "reconciled_evidence", "released_at" => Time.current.iso8601))
    later_run = create(:agent_run, :completed, project:, issue: parent, pull_request_number: 232)

    described_class.call(agent_run: later_run, assessment: gaps([ human_gap("Accessibility sign-off", source: evidence_owner) ]))

    occurrences = notification.reload.metadata.fetch("prerequisites")
    expect(occurrences.size).to eq(1)
    expect(occurrences.sole).to include("criterion" => "Accessibility sign-off", "origin_agent_run_id" => later_run.id)
    expect(notification).to be_active
  end

  it "keeps a typed workflow prerequisite merged from another run" do # @spec PARTIAL-CLOSEOUT-041
    evidence_owner = create(:issue, :in_progress, project:, github_state: "open")
    earlier_run = create(:agent_run, :completed, project:, issue: parent, pull_request_number: 241)
    later_run = create(:agent_run, :completed, project:, issue: parent, pull_request_number: 242)
    workflow = FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW

    described_class.call(agent_run: earlier_run, assessment: gaps([
      human_gap("Independent evaluation", source: evidence_owner).merge("workflow" => workflow)
    ]))
    described_class.call(agent_run: later_run, assessment: gaps([
      human_gap("Accessibility sign-off", source: evidence_owner).merge("workflow" => workflow)
    ]))

    notification = Notification.find_by!(subject: evidence_owner, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
    expect(notification.metadata).to include("workflow" => workflow)
    expect(notification.metadata.fetch("prerequisites").map { |occurrence| occurrence.fetch("criterion") })
      .to contain_exactly("Independent evaluation", "Accessibility sign-off")
  end

  it "records unknown attribution without fabricating an Inbox human task" do # @spec PARTIAL-CLOSEOUT-041
    described_class.call(agent_run: run, assessment: gaps([ unattributed_gap("Independent RDR-070 reference judgments") ]))

    expect(Notification.where(source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)).not_to exist
    expect(run.reload.reconciliation).to include(
      "status" => "reassessment_required",
      "unknown_attribution_count" => 1
    )
  end

  it "records unknown attribution as a bounded reassessment when the attributed owner is unavailable" do # @spec PARTIAL-CLOSEOUT-041
    closed_owner = create(:issue, :in_progress, project:, github_state: "closed")

    described_class.call(agent_run: run, assessment: gaps([ human_gap("Reference judgments", source: closed_owner) ]))

    expect(Notification.where(source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)).not_to exist
    expect(run.reload.reconciliation).to include("status" => "reassessment_required", "unknown_attribution_count" => 1)
  end

  it "surfaces the reassessment requirement as a non-blocking Inbox item" do # @spec PARTIAL-CLOSEOUT-041
    described_class.call(agent_run: run, assessment: gaps([
      unattributed_gap("Independent RDR-070 reference judgments", reason: "The owning criterion could not be matched.")
    ]))

    item = Notification.find_by!(subject: parent, source: PartialCloseouts::REASSESSMENT_NOTIFICATION_SOURCE)
    expect(item).not_to be_blocking
    expect(item.severity).to eq("error")
    expect(item.title).to eq("A closeout prerequisite needs ownership reassessment")
    expect(item.description).to include("Independent RDR-070 reference judgments: The owning criterion could not be matched.")
    expect(item.metadata).to include("origin_agent_run_id" => run.id)
    expect(item.metadata.fetch("unknown_attribution")).to contain_exactly(
      include("criterion" => "Independent RDR-070 reference judgments", "reason" => "The owning criterion could not be matched.")
    )
  end

  it "resolves the reassessment item once a later assessment establishes ownership" do # @spec PARTIAL-CLOSEOUT-041
    described_class.call(agent_run: run, assessment: gaps([ unattributed_gap("Reference judgments") ]))
    item = Notification.find_by!(subject: parent, source: PartialCloseouts::REASSESSMENT_NOTIFICATION_SOURCE)
    owner = create(:issue, :in_progress, project:, github_state: "open")

    described_class.call(agent_run: run, assessment: gaps([ human_gap("Reference judgments", source: owner) ]))

    expect(item.reload.resolved_at).to be_present
    expect(Notification.find_by!(subject: owner, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)).to be_active
    expect(run.reload.reconciliation).to include("status" => "awaiting_operator", "unknown_attribution_count" => 0)
  end

  it "preserves a prior operator gate when the later assessment cannot attribute the prerequisite" do # @spec PARTIAL-CLOSEOUT-041
    described_class.call(agent_run: run, assessment: gaps([ human_gap("Reference judgments") ]))
    notification = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)

    described_class.call(agent_run: run, assessment: gaps([ unattributed_gap("Reference judgments") ]))

    expect(notification.reload).to be_active
    expect(notification.metadata).not_to include("released_by")
    expect(run.reload.reconciliation).to include("status" => "reassessment_required", "unknown_attribution_count" => 1)
  end

  it "reconciles a proven misplaced child occurrence without releasing its true owner" do # @spec PARTIAL-CLOSEOUT-041
    evidence_owner = create(:issue, :in_progress, project:, github_number: 4662, github_state: "open")
    described_class.call(agent_run: run, assessment: gaps([ human_gap("Reference judgments") ]))
    child_notification = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)

    described_class.call(agent_run: run, assessment: gaps([ human_gap("Reference judgments", source: evidence_owner) ]))

    expect(child_notification.reload).not_to be_active
    expect(child_notification.metadata).to include("released_by" => "reconciled_attribution")
    expect(Notification.find_by!(subject: evidence_owner, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)).to be_active
  end

  it "persists external work separately from human prerequisite evidence" do # @spec PARTIAL-CLOSEOUT-038
    described_class.call(agent_run: run, assessment: gaps([ {
      "criterion" => "Agent harness support", "kind" => "external",
      "next_step" => "Wait for viamin/agent-harness#517 to close.",
      "external_dependency" => { "owner" => "viamin", "repo" => "agent-harness", "number" => 517 }
    } ]))

    notification = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
    occurrence = notification.metadata.fetch("prerequisites").sole
    expect(occurrence).to include("kind" => "external",
      "external_dependency" => { "owner" => "viamin", "repo" => "agent-harness", "number" => 517 })
    expect(parent.issue_dependencies.find_by(depends_on_owner: "viamin", depends_on_repo: "agent-harness", depends_on_number: 517)).to be_present
  end

  it "replays a mixed-case external dependency onto the same normalized row" do # @spec PARTIAL-CLOSEOUT-038
    mixed_case_gap = {
      "criterion" => "Agent harness support", "kind" => "external",
      "next_step" => "Wait for Viamin/Agent-Harness#517 to close.",
      "external_dependency" => { "owner" => "Viamin", "repo" => "Agent-Harness", "number" => 517 }
    }

    described_class.call(agent_run: run, assessment: gaps([ mixed_case_gap ]))

    replayed_run = AgentRun.find(run.id)
    allow(replayed_run.project).to receive(:client).and_return(client)
    expect {
      described_class.call(agent_run: replayed_run, assessment: gaps([ mixed_case_gap ]))
    }.not_to raise_error
    expect(parent.issue_dependencies.where(depends_on_owner: "viamin", depends_on_repo: "agent-harness", depends_on_number: 517).count).to eq(1)
  end

  it "marks a dedicated facet-confidence evaluation prerequisite for its typed Inbox workflow" do # @spec FACET-CONFIDENCE-022
    described_class.call(agent_run: run, assessment: gaps([ {
      "criterion" => "Independent evaluation", "kind" => "human", "next_step" => "Record each judgment.",
      "attribution" => attributed_to(parent),
      "workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW
    } ]))

    notification = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
    expect(notification.metadata).to include("workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW)
  end

  it "publishes a stable identity for each human prerequisite occurrence" do # @spec PARTIAL-CLOSEOUT-033
    described_class.call(agent_run: run, assessment: gaps([
      human_gap("macOS acceptance"), human_gap("Accessibility sign-off")
    ]))

    occurrences = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
      .metadata.fetch("prerequisites")
    expect(occurrences.map { |occurrence| occurrence.fetch("identity") }).to all(match(/\A[0-9a-f]{64}\z/))
    expect(occurrences.map { |occurrence| occurrence.fetch("criterion") }).to contain_exactly("macOS acceptance", "Accessibility sign-off")
  end

  it "uses the attributed source's current revision for every human prerequisite occurrence" do # @spec PARTIAL-CLOSEOUT-041
    expected_revision = PartialCloseouts::Assessment.source_revision_for(parent)
    create(:agent_run, :completed, project:, issue: parent,
      reconciliation: { "assessment" => { "source_revision" => "newer-assessment-b-revision" } })

    described_class.call(agent_run: run, assessment: gaps([
      human_gap("macOS acceptance"), human_gap("Accessibility sign-off")
    ]).merge("source_revision" => expected_revision))

    occurrences = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
      .metadata.fetch("prerequisites")
    expect(occurrences).to all(include("source_revision" => expected_revision,
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(parent)))
  end

  it "excludes technical results from a paired authorization occurrence revision" do # @spec PARTIAL-CLOSEOUT-050
    create(:agent_run, :completed, project:, issue: parent, reconciliation: {
      TechnicalPrerequisites::Evidence::RECONCILIATION_KEY => {
        "status" => "completed", "criterion" => "Prior environment check"
      }
    })
    authorization_gap = human_gap("Authorize the representative environment").merge(
      "technical_authorization_id" => "representative-environment-v1"
    )

    described_class.call(agent_run: run, assessment: gaps([ authorization_gap ]))

    occurrence = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
      .metadata.fetch("prerequisites").sole
    expect(occurrence.fetch("source_revision"))
      .to eq(TechnicalPrerequisites::Authorization.source_revision_for(parent))
    expect(occurrence.fetch("source_revision")).not_to eq(PartialCloseouts::Assessment.source_revision_for(parent))
  end

  it "preserves submitted evidence when reconciling the prerequisite again" do # @spec PARTIAL-CLOSEOUT-033
    gap = human_gap("macOS acceptance")
    described_class.call(agent_run: run, assessment: gaps([ gap ]))
    notification = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
    occurrence = notification.metadata.fetch("prerequisites").sole
    actor = create(:user, account: project.account)
    PartialCloseouts::SubmitEvidence.call(notification:, actor:, prerequisite_identity: occurrence.fetch("identity"),
      evidence_url: "https://evidence.example.test/report", explanation: "Pilot report attached.")
    submission = notification.reload.metadata.fetch("evidence_submissions").sole

    described_class.call(agent_run: run, assessment: gaps([ gap ]))

    expect(notification.reload.metadata.fetch("evidence_submissions")).to eq([ submission ])
  end

  it "marks submitted evidence stale when reconciliation changes its source revision" do # @spec PARTIAL-CLOSEOUT-033
    gap = human_gap("macOS acceptance")
    source_revision = Issues::CloseoutEvidence.call(parent).digest
    run.update!(reconciliation: { "assessment" => { "source_revision" => source_revision } })
    described_class.call(agent_run: run, assessment: gaps([ gap ]).merge("source_revision" => source_revision))
    notification = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
    occurrence = notification.metadata.fetch("prerequisites").sole
    actor = create(:user, account: project.account)
    PartialCloseouts::SubmitEvidence.call(notification:, actor:, prerequisite_identity: occurrence.fetch("identity"),
      evidence_url: "https://evidence.example.test/report", explanation: "Pilot report attached.")

    create(:issue, :pull_request, project:, parent_issue: parent, github_state: "closed", pr_review_phase: "merged")
    revised_source_revision = Issues::CloseoutEvidence.call(parent).digest
    run.update!(reconciliation: run.reconciliation.merge("assessment" => { "source_revision" => revised_source_revision }))
    described_class.call(agent_run: run, assessment: gaps([ gap ]).merge("source_revision" => revised_source_revision))

    submission = notification.reload.metadata.fetch("evidence_submissions").sole
    expect(submission).to include("outcome" => "stale",
      "reason" => "The closeout evidence changed; submit evidence for the current prerequisite revision.")
  end

  it "marks submitted evidence stale when the occurrence identity changes at the same source revision" do # @spec PARTIAL-CLOSEOUT-033
    source_revision = "unchanged-source-revision"
    gap = human_gap("macOS acceptance")
    described_class.call(agent_run: run, assessment: gaps([ gap ]).merge("source_revision" => source_revision))
    notification = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
    occurrence = notification.metadata.fetch("prerequisites").sole
    actor = create(:user, account: project.account)
    PartialCloseouts::SubmitEvidence.call(notification:, actor:, prerequisite_identity: occurrence.fetch("identity"),
      evidence_url: "https://evidence.example.test/report", explanation: "Pilot report attached.")

    revised_gap = gap.merge("next_step" => "Run the revised pilot.")
    described_class.call(agent_run: run, assessment: gaps([ revised_gap ]).merge("source_revision" => source_revision))

    submission = notification.reload.metadata.fetch("evidence_submissions").sole
    expect(submission).to include("outcome" => "stale",
      "reason" => "The closeout evidence changed; submit evidence for the current prerequisite revision.")
  end

  it "reconciles changed policy guidance while preserving the unresolved prerequisite" do # @spec PARTIAL-CLOSEOUT-031
    first = policy_gap(revision: "v1", next_step: "Complete the team review.")
    described_class.call(agent_run: run, assessment: gaps([ first ]))
    notification = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)

    replacement = policy_gap(revision: "v2", next_step: "Select the replacement policy, then record its review evidence.").merge(
      "policy_selection" => { "required" => true, "next_step" => "Select team-review v2 or another approved team policy." }
    )
    described_class.call(agent_run: run, assessment: gaps([ replacement ]))
    described_class.call(agent_run: run, assessment: gaps([ replacement ]))

    expect(notification.reload).to be_active
    expect(notification.description).to include("Select the replacement policy")
    expect(notification.metadata).to include(
      "prerequisite_identity" => a_string_matching(/\A[0-9a-f]{64}\z/),
      "policy_selection" => { "required" => true,
        "next_step" => "Select team-review v2 or another approved team policy." }
    )
    expect(notification.metadata.fetch("references")).to contain_exactly(hash_including("revision" => "v2"))
    expect(notification.metadata.fetch("superseded_references")).to contain_exactly(hash_including("revision" => "v1"))
    blocker = Issues::CloseoutStatus.call(parent, eligible_issue_ids: [], continuation_eligible_issue_ids: []).blockers.first
    expect(blocker.recovery).to include("Replacement policy action: Select team-review v2")
  end

  it "preserves superseded references after the prior notification was dismissed" do # @spec PARTIAL-CLOSEOUT-031
    described_class.call(agent_run: run, assessment: gaps([ policy_gap(revision: "v1", next_step: "Complete the team review.") ]))
    notification = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
    notification.update!(dismissed_at: Time.current)

    described_class.call(agent_run: run, assessment: gaps([ policy_gap(revision: "v2", next_step: "Complete the revised team review.") ]))

    expect(notification.reload.metadata.fetch("superseded_references"))
      .to contain_exactly(hash_including("revision" => "v1"))
  end

  it "uses one prerequisite identity for semantically identical nested hashes" do # @spec PARTIAL-CLOSEOUT-031
    first = policy_gap(revision: "v1", next_step: "Complete the team review.").merge(
      "policy_selection" => { "required" => true, "next_step" => "Select a policy." }
    )
    described_class.call(agent_run: run, assessment: gaps([ first ]))
    notification = Notification.find_by!(subject: parent, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
    first_identity = notification.metadata.fetch("prerequisite_identity")

    reordered = first.merge(
      "policy_selection" => { "next_step" => "Select a policy.", "required" => true },
      "references" => first.fetch("references").map { |reference| reference.to_a.reverse.to_h }
    )
    described_class.call(agent_run: run, assessment: gaps([ reordered ]))

    expect(notification.reload.metadata.fetch("prerequisite_identity")).to eq(first_identity)
    expect(notification.metadata).not_to have_key("superseded_references")
  end

  # @spec NO-OUTPUT-ISSUE-007
  it "labels a created owner issue for automation and generated routing" do
    created = OpenStruct.new(number: 445, html_url: "https://example.test/issues/445", id: 445, title: "Finish dispatch", body: "")
    allow(client).to receive(:create_issue).and_return(created)
    allow(Issues::UpsertFromGithub).to receive(:call).and_return(create(:issue, project: project, github_number: 445))

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "title" => "Finish dispatch", "body" => "Wire dispatch" } ]))

    expect(client).to have_received(:create_issue).with(
      project.full_name,
      hash_including(labels: %w[paid-automation paid-generated])
    )
  end

  it "raises the intended validation when the agent gap omits a title" do
    allow(client).to receive(:create_issue)

    expect {
      described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "body" => "Wire dispatch" } ]))
    }.to raise_error(ArgumentError, "agent gap title is required")
    expect(client).not_to have_received(:create_issue)
  end

  # @spec NO-OUTPUT-ISSUE-007
  it "raises the intended validation when a human gap omits next_step" do
    expect {
      described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "sign-off", "kind" => "human" } ]))
    }.to raise_error(ArgumentError, "human gap next_step is required")
    expect(Notification.where(subject: parent, blocking: true)).not_to exist
  end

  # @spec NO-OUTPUT-ISSUE-007
  it "raises the intended validation when a human gap carries a blank next_step" do
    expect {
      described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "sign-off", "kind" => "human", "next_step" => "  " } ]))
    }.to raise_error(ArgumentError, "human gap next_step is required")
    expect(Notification.where(subject: parent, blocking: true)).not_to exist
  end

  it "publishes one aggregated notification covering every human prerequisite" do
    described_class.call(agent_run: run, assessment: gaps([
      human_gap("macOS acceptance", next_step: "Run the approved macOS pilot."),
      human_gap("security sign-off", next_step: "Approve the audit in the portal.")
    ]))

    notifications = Notification.where(subject: parent, blocking: true)
    expect(notifications.count).to eq(1)
    expect(notifications.first.title).to eq("2 partial-closeout prerequisites need operator action")
    expect(notifications.first.description).to include("macOS acceptance: Run the approved macOS pilot.")
    expect(notifications.first.description).to include("security sign-off: Approve the audit in the portal.")
  end

  it "does not attach the parent issue to itself when reuse guesses its number" do
    created = OpenStruct.new(number: 447, html_url: "https://example.test/issues/447", id: 447, title: "Finish dispatch", body: "")
    allow(client).to receive(:create_issue).and_return(created)
    allow(Issues::UpsertFromGithub).to receive(:call).and_return(create(:issue, project: project, github_number: 447))

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "owner_issue_number" => parent.github_number, "title" => "Finish dispatch" } ]))

    expect(parent.issue_dependencies.where(depends_on_issue: parent)).to be_empty
    expect(IssueDependency.where(issue: parent).count).to eq(1)
  end

  it "writes dependency lines through the project's configured conventions" do
    create(:project_convention_override,
      project: project,
      key: "issue_dependency_format",
      value: { "depends_on_prefix" => "Requires", "blocked_by_prefix" => "Awaits", "heading" => "## Blockers" })
    owner = create(:issue, project: project, github_state: "open", paid_state: "new")

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "owner_issue_number" => owner.github_number } ]))

    expect(client).to have_received(:update_issue).with(
      project.full_name, parent.github_number,
      body: a_string_including("## Blockers").and(a_string_including("- Acceptance of ##{owner.github_number}"))
    )
  end

  # @spec DEPENDENCY-DECLARATIONS-013 PARTIAL-CLOSEOUT-039
  it "preserves local, tracked cross-project, and unresolved external target identities" do
    local = create(:issue, project:, github_number: 4, github_state: "open")
    crystalball = create(:project, account: project.account, owner: "viamin", repo: "crystalball")
    tracked = create(:issue, project: crystalball, github_number: 3, github_state: "open")
    create(:issue_dependency, issue: parent, depends_on_issue: local, requires_deployment: true)
    create(:issue_dependency, issue: parent, depends_on_issue: tracked, requires_deployment: true)
    create(:issue_dependency, issue: parent, depends_on_issue: nil,
      depends_on_owner: "other", depends_on_repo: "external", depends_on_number: 3)

    described_class.call(agent_run: run, assessment: gaps([]))

    local_references, qualified_references = Issues::ParseDependencies.extract(body: updated_body.sole)
    expect(local_references).to eq(4 => true)
    expect(qualified_references).to eq({ [ "viamin", "crystalball", 3 ] => true, [ "other", "external", 3 ] => false })
  end

  # @spec DEPENDENCY-DECLARATIONS-013 PARTIAL-CLOSEOUT-039
  it "publishes a tracked upstream target with its issue repository identity" do
    upstream_project = create(:project, :upstream_pr_target, account: project.account,
      owner: "contributor", repo: "paid-fork", upstream_full_name: "viamin/paid")
    tracked = create(:issue, project: upstream_project, github_number: 3, github_state: "open")
    direct_project = create(:project, account: project.account, owner: "viamin", repo: "paid")
    create(:issue, project: direct_project, github_number: 3, github_state: "open")
    create(:issue_dependency, issue: parent, depends_on_issue: tracked)

    described_class.call(agent_run: run, assessment: gaps([]))

    parent.update!(body: updated_body.sole)
    Issues::ParseDependencies.call(issue: parent)

    local_references, qualified_references = Issues::ParseDependencies.extract(body: parent.body)
    expect(local_references).to be_empty
    expect(qualified_references).to eq([ "viamin", "paid", 3 ] => false)
    expect(parent.reload.dependencies).to contain_exactly(tracked)
    expect(parent.issue_dependencies.where(depends_on_issue_id: nil)).to be_empty
  end

  # @spec DEPENDENCY-DECLARATIONS-013 PARTIAL-CLOSEOUT-039
  it "preserves a tracked project binding when projects share the source repository" do
    upstream_project = create(:project, :upstream_pr_target, account: project.account,
      owner: "contributor", repo: "paid-fork", upstream_full_name: project.issue_target_repository.upcase)
    tracked = create(:issue, project: upstream_project, github_number: 4, github_state: "open")
    direct_target = create(:issue, project:, github_number: 4, github_state: "open")
    create(:issue_dependency, issue: parent, depends_on_issue: tracked)
    live_body = bounded_dependency_fixture("Human edit\n\n## Dependencies\n\n- Depends on #4")
    allow(client).to receive(:issue).and_return(OpenStruct.new(body: live_body))

    described_class.call(agent_run: run, assessment: gaps([]))

    parent.update!(body: updated_body.sole)
    Issues::ParseDependencies.call(issue: parent)

    expect(direct_target).to be_present
    expect(parent.reload.dependencies).to contain_exactly(tracked)
    expect(parent.body).to include("Acceptance of #{project.issue_target_repository.downcase}#4")
  end

  # @spec DEPENDENCY-DECLARATIONS-013 PARTIAL-CLOSEOUT-039
  [ false, true ].each do |requires_deployment|
    it "preserves an independent live local prerequisite with deployment=#{requires_deployment}" do
      create(:project_convention_override, project:, key: "issue_dependency_format",
        value: { "depends_on_prefix" => "Requires", "blocked_by_prefix" => "Awaits", "heading" => "## Blockers" })
      project.update!(pr_target: "own_repo", upstream_full_name: nil)
      local = create(:issue, project:, github_number: 34, github_state: "open")
      other = create(:project, account: project.account, owner: "other", repo: "dependency")
      tracked = create(:issue, project: other, github_number: 34, github_state: "open")
      create(:issue_dependency, issue: parent, depends_on_issue: tracked)
      local_line = requires_deployment ? "- Deployment of #34" : "- Acceptance of #34"
      live_body = "Human edit\n\n## Blockers\n\n#{ProjectConventions::IssueDependencies.block(lines: [ local_line ])}\n\n## Acceptance\n\nKeep these criteria"
      allow(client).to receive(:issue).and_return(OpenStruct.new(body: live_body))

      described_class.call(agent_run: run, assessment: gaps([]))

      expect(updated_body.sole).to include(local_line, "- Acceptance of other/dependency#34", "Keep these criteria")
      parent.update!(body: updated_body.sole)
      Issues::ParseDependencies.call(issue: parent)
      expect(parent.reload.dependencies).to contain_exactly(local, tracked)
      expect(parent.issue_dependencies.find_by!(depends_on_issue: local).requires_deployment?).to eq(requires_deployment)
      expect(parent.issue_dependencies.find_by!(depends_on_issue: tracked).requires_deployment?).to be(false)
      expect(run.reload.reconciliation.fetch("status")).to eq("pending_sync")
    end

    it "preserves a live local prerequisite beside an unresolved external target with deployment=#{requires_deployment}" do
      local = create(:issue, project:, github_number: 34, github_state: "open")
      external = create(:issue_dependency, issue: parent, depends_on_issue: nil,
        depends_on_owner: "untracked", depends_on_repo: "external", depends_on_number: 34)
      local_line = requires_deployment ? "- Deployment of #34" : "- Acceptance of #34"
      allow(client).to receive(:issue).and_return(OpenStruct.new(body: "Human edit\n\n## Dependencies\n\n#{ProjectConventions::IssueDependencies.block(lines: [ local_line ])}"))

      described_class.call(agent_run: run, assessment: gaps([]))

      expect(updated_body.sole).to include(local_line, "- Acceptance of untracked/external#34")
      parent.update!(body: updated_body.sole)
      Issues::ParseDependencies.call(issue: parent)
      expect(parent.reload.dependencies).to contain_exactly(local)
      expect(parent.issue_dependencies.find_by!(depends_on_issue: local).requires_deployment?).to eq(requires_deployment)
      expect(external.reload.requires_deployment?).to be(false)
      expect(parent.issue_dependencies.where(depends_on_issue_id: nil).pluck(:id)).to eq([ external.id ])
    end
  end

  # @spec DEPENDENCY-DECLARATIONS-013 PARTIAL-CLOSEOUT-039
  it "does not add a local same-number dependency when the live body already declares the tracked target" do
    local_same_number = create(:issue, project:, github_number: 3, github_state: "open")
    crystalball = create(:project, account: project.account, owner: "viamin", repo: "crystalball")
    tracked = create(:issue, project: crystalball, github_number: 3, github_state: "open")
    create(:issue_dependency, issue: parent, depends_on_issue: tracked)
    live_body = bounded_dependency_fixture("Human edit\n\n## Dependencies\n\n- Depends on viamin/crystalball#3")
    allow(client).to receive(:issue).and_return(OpenStruct.new(body: live_body))

    described_class.call(agent_run: run, assessment: gaps([]))

    expect(local_same_number).to be_present
    expect(client).not_to have_received(:update_issue)
    local_references, qualified_references = Issues::ParseDependencies.extract(body: live_body)
    expect(local_references).to be_empty
    expect(qualified_references).to eq([ "viamin", "crystalball", 3 ] => false)
  end

  # @spec DEPENDENCY-DECLARATIONS-013 PARTIAL-CLOSEOUT-039
  it "does not rewrite an equivalent qualified deployment declaration" do
    crystalball = create(:project, account: project.account, owner: "ViAmin", repo: "CrystalBall")
    tracked = create(:issue, project: crystalball, github_number: 3, github_state: "open")
    create(:issue_dependency, issue: parent, depends_on_issue: tracked, requires_deployment: true)
    live_body = bounded_dependency_fixture("Human edit\n\n## Dependencies\n\n- Blocked by deployment of viamin/crystalball#3")
    allow(client).to receive(:issue).and_return(OpenStruct.new(body: live_body))

    described_class.call(agent_run: run, assessment: gaps([]))

    expect(client).not_to have_received(:update_issue)
    _, qualified_references = Issues::ParseDependencies.extract(body: live_body)
    expect(qualified_references).to eq([ "viamin", "crystalball", 3 ] => true)
  end

  it "appends under the existing heading instead of adding a second one" do
    parent.update!(body: bounded_dependency_fixture("Original body\n\n## Dependencies\n\n- Depends on #1"))
    owner = create(:issue, project: project, github_state: "open", paid_state: "new")

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "owner_issue_number" => owner.github_number } ]))

    expect(client).to have_received(:update_issue) do |_, _, body:|
      expect(body.scan("## Dependencies").count).to eq(1)
      expect(body).to include("- Acceptance of ##{owner.github_number}")
    end
  end

  # @spec NO-OUTPUT-ISSUE-007
  it "rewrites from the live GitHub body so human edits made since the last sync survive" do
    parent.update!(body: "Stale local body")
    owner = create(:issue, project: project, github_state: "open", paid_state: "new")
    allow(client).to receive(:issue).and_return(OpenStruct.new(body: "Human-edited body\n\n## Notes\n\nedited on GitHub"))

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "owner_issue_number" => owner.github_number } ]))

    expect(client).to have_received(:update_issue) do |_, _, body:|
      expect(body).to include("Human-edited body")
      expect(body).not_to include("Stale local body")
      expect(body).to include("- Acceptance of ##{owner.github_number}")
    end
    expect(parent.reload.body).to include("Human-edited body")
  end

  # @spec NO-OUTPUT-ISSUE-007
  it "inserts new lines inside the dependencies section when later sections follow the heading" do
    allow(client).to receive(:issue).and_return(OpenStruct.new(
      body: "Original body\n\n## Dependencies\n\n#{ProjectConventions::IssueDependencies.block(lines: [ 'Acceptance of #1' ])}\n\n## Acceptance\n\n- criterion A"
    ))
    owner = create(:issue, project: project, github_state: "open", paid_state: "new")

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "owner_issue_number" => owner.github_number } ]))

    expect(client).to have_received(:update_issue) do |_, _, body:|
      dependencies_section = body[/## Dependencies\n.*?(?=\n## |\z)/m]
      expect(dependencies_section).to include("- Acceptance of ##{owner.github_number}")
      expect(body).to include("## Acceptance\n\n- criterion A")
    end
  end

  # @spec NO-OUTPUT-ISSUE-007
  it "resumes from a marker on an already-synced local issue without filing again" do
    allow(client).to receive(:create_issue)
    existing = create(:issue, project: project, github_state: "open",
      body: "Wire dispatch\n\n<!-- paid:partial-closeout:#{run.id}:0 -->")

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "title" => "Finish dispatch", "body" => "Wire dispatch" } ]))

    expect(client).not_to have_received(:create_issue)
    expect(parent.issue_dependencies.find_by(depends_on_issue: existing)).to be_present
  end

  # @spec NO-OUTPUT-ISSUE-007
  it "records the created number before the local upsert so a crash mid-reconcile does not duplicate the issue" do
    owner_number = parent.github_number + 1
    created = OpenStruct.new(number: owner_number, html_url: "https://example.test/issues/#{owner_number}",
      id: owner_number, title: "Finish dispatch", body: "")
    allow(client).to receive(:create_issue).and_return(created)
    allow(Issues::UpsertFromGithub).to receive(:call).and_raise(StandardError, "upsert crashed")

    expect {
      described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "title" => "Finish dispatch", "body" => "Wire dispatch" } ]))
    }.to raise_error(StandardError, "upsert crashed")
    expect(run.reconciliation.dig("gaps", "0", "owner_issue_number")).to eq(owner_number)

    # A later sync landed the created issue locally; the retry must reuse it.
    synced = create(:issue, project: project, github_number: owner_number, github_state: "open")
    allow(Issues::UpsertFromGithub).to receive(:call).and_call_original

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "title" => "Finish dispatch", "body" => "Wire dispatch" } ]))

    expect(client).to have_received(:create_issue).once
    expect(parent.reload.issue_dependencies.find_by(depends_on_issue: synced)).to be_present
    expect(run.reload.reconciliation.fetch("status")).to eq("pending_sync")
  end

  # @spec NO-OUTPUT-ISSUE-007
  it "recovers a remotely created marked issue after a crash before its number is persisted" do
    marker = "<!-- paid:partial-closeout:#{run.id}:0 -->"
    remote_issue = OpenStruct.new(number: 449, html_url: "https://example.test/issues/449", id: 449, title: "Finish dispatch", body: "Wire dispatch\n\n#{marker}")
    synced = create(:issue, project: project, github_number: 449, github_state: "open")
    allow(client).to receive(:create_issue).and_raise(SystemExit, "worker crashed")

    expect {
      described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "title" => "Finish dispatch", "body" => "Wire dispatch" } ]))
    }.to raise_error(SystemExit, "worker crashed")
    expect(run.reload.reconciliation.dig("gaps", "0", "marker")).to eq(marker)

    allow(run.project).to receive(:client).and_return(client)
    allow(client).to receive(:search_issues)
      .with(%(repo:#{project.full_name} is:issue state:open in:body "#{marker}"), per_page: 100)
      .and_return(OpenStruct.new(items: [ remote_issue ]))
    allow(Issues::UpsertFromGithub).to receive(:call).with(project:, github_issue: remote_issue).and_return(synced)

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "title" => "Finish dispatch", "body" => "Wire dispatch" } ]))

    expect(client).to have_received(:create_issue).once
    expect(parent.reload.issue_dependencies.find_by(depends_on_issue: synced)).to be_present
  end

  # @spec NO-OUTPUT-ISSUE-007
  it "creates an owner when a recorded attempt never reached GitHub" do
    marker = "<!-- paid:partial-closeout:#{run.id}:0 -->"
    run.update!(reconciliation: { "gaps" => { "0" => { "status" => "creating", "marker" => marker } } })
    created = OpenStruct.new(number: 450, html_url: "https://example.test/issues/450", id: 450, title: "Finish dispatch", body: "Wire dispatch\n\n#{marker}")
    owner = create(:issue, project: project, github_number: 450, github_state: "open")
    allow(client).to receive(:search_issues)
      .with(%(repo:#{project.full_name} is:issue state:open in:body "#{marker}"), per_page: 100)
      .and_return(OpenStruct.new(items: []))
    allow(client).to receive(:create_issue).and_return(created)
    allow(Issues::UpsertFromGithub).to receive(:call).with(project:, github_issue: created).and_return(owner)

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "title" => "Finish dispatch", "body" => "Wire dispatch" } ]))

    expect(client).to have_received(:create_issue).once
    expect(parent.reload.issue_dependencies.find_by(depends_on_issue: owner)).to be_present
  end

  it "does not recover the parent itself from a recorded owner number" do
    run.update!(reconciliation: { "gaps" => { "0" => { "owner_issue_number" => parent.github_number, "status" => "creating" } } })
    created = OpenStruct.new(number: 449, html_url: "https://example.test/issues/449", id: 449, title: "Finish dispatch", body: "")
    allow(client).to receive(:create_issue).and_return(created)
    allow(Issues::UpsertFromGithub).to receive(:call).and_return(create(:issue, project: project, github_number: 449))

    described_class.call(agent_run: run, assessment: gaps([ { "criterion" => "dispatch", "title" => "Finish dispatch" } ]))

    expect(client).to have_received(:create_issue).once
    expect(parent.issue_dependencies.where(depends_on_issue: parent)).to be_empty
  end

  def gaps(gaps)
    { "gaps" => gaps }
  end

  def policy_gap(revision:, next_step:)
    human_gap("review policy", next_step:).merge(
      "references" => [ { "kind" => "policy", "key" => "team-review", "revision" => revision,
        "label" => "Team review #{revision}", "url" => "https://example.test/policies/team-review/#{revision}" } ]
    )
  end

  def human_gap(criterion, source: parent, next_step: "Run the pilot.")
    { "criterion" => criterion, "kind" => "human", "next_step" => next_step,
      "attribution" => attributed_to(source, criterion) }
  end

  def unattributed_gap(criterion, reason: "The owning issue could not be established.")
    { "criterion" => criterion, "kind" => "human", "next_step" => "Record the independent judgments.",
      "attribution" => { "coverage" => "unknown", "reason" => reason } }
  end

  def attributed_to(source, criterion = "Independent evaluation")
    { "coverage" => "established", "source_issue_number" => source.github_number,
      "owner_issue_number" => source.github_number, "criterion" => criterion }
  end
end
