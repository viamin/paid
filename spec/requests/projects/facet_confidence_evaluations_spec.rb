# frozen_string_literal: true

require "rails_helper"

# End-to-end UI flow for the facet-confidence closeout evaluation from the
# partial-closeout Inbox entry point: start/resume a persisted evaluation for
# the originating closeout, record blinded reference judgments (expectations
# and shapes hidden), freeze, and read the compiled report that returns to the
# Inbox item — with authorization and tenant isolation enforced on direct
# links and actions.
# @spec FACET-CONFIDENCE-020
# @spec FACET-CONFIDENCE-021
# @spec FACET-CONFIDENCE-022
RSpec.describe "Projects::FacetConfidenceEvaluations" do
  let(:account) { create(:account) }
  let(:owner) { create(:user, :owner, account: account) }
  let(:member) { create(:user, :member, account: account) }
  let(:github_token) { create(:github_token, account: account, created_by: owner) }
  let(:project) do
    create(:project, account: account, github_token: github_token, created_by: owner,
      owner: "acme", repo: "alpha", auto_pick_enabled: true, active: true)
  end
  # A stalled closeout that is continuation-eligible: merged child-PR evidence,
  # no unresolved blockers — the state the Inbox packet renders as ready.
  let(:issue) { create(:issue, project: project, github_number: 30, paid_state: "in_progress") }

  before do
    create(:issue, :pull_request, project: project, github_number: 31, github_state: "closed",
      pr_review_phase: "merged", parent_issue_id: issue.id, created_at: 2.days.ago)
    sign_in owner
  end

  def entry_id(entry_kind, record)
    "#{entry_kind}:#{record.id}"
  end

  def start_evaluation!(issue_id: issue.id)
    post project_facet_confidence_evaluations_path(project), params: { issue_id: issue_id }
    evaluation = issue.facet_confidence_evaluations.find_by(issue_id: issue_id)
    expect(response).to redirect_to(project_facet_confidence_evaluation_path(project, evaluation))
    evaluation
  end

  def judgment_params(corpus_case, overrides = {})
    expected = corpus_case.fetch("expected")
    references = corpus_case.fetch("evidence").map { |item| item.fetch("reference") }
    {
      verdict: expected.fetch("status"),
      intent_band: expected.fetch("intent_band"),
      technical_band: expected.fetch("technical_band"),
      readiness: expected.fetch("readiness"),
      cited_evidence_reference: (expected["must_cite"] || references).first,
      reason: "Re-derived from the cited statements."
    }.merge(overrides)
  end

  def label!(evaluation, corpus_case, overrides = {})
    post label_project_facet_confidence_evaluation_path(project, evaluation),
      params: { case_id: corpus_case.fetch("id"), **judgment_params(corpus_case, overrides) }
  end

  def label_all!(evaluation)
    evaluation.corpus.cases.each { |corpus_case| label!(evaluation, corpus_case) }
  end

  def typed_evaluation_notification!
    create(:notification, :error, account:, subject: issue,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      title: "Remediation Required", description: "Internal closeout prose.",
      metadata: { "workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW })
  end

  def typed_collection_notification!(parent:, collection:)
    create(:notification, :error, account:, subject: collection,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      metadata: { "workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW,
        "prerequisites" => [ { "identity" => "collection-#{collection.github_number}",
          "workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW,
          "source_issue_number" => parent.github_number, "source_revision" => nil } ] })
  end

  def merged_pr_for!(parent_issue:, number:)
    create(:issue, :pull_request, project: project, github_number: number, github_state: "closed",
      pr_review_phase: "merged", parent_issue_id: parent_issue.id, created_at: 2.days.ago)
  end

  # A reassessed closeout records its assessment snapshot — and with it the
  # closeout's current source revision — on a completed run.
  def record_closeout_assessment!(work_item: issue)
    run = create(:agent_run, :completed, project: project, issue: work_item)
    run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(run,
      { "classification" => "complete", "criteria" => [], "gaps" => [] }) })
    run.reconciliation.dig("assessment", "source_revision")
  end

  it "starts from the Inbox entry point and resumes the same evaluation on repeated clicks" do
    evaluation = start_evaluation!

    expect(evaluation).to have_attributes(status: "labeling", issue: issue, created_by: owner)

    post project_facet_confidence_evaluations_path(project), params: { issue_id: issue.id }

    expect(issue.facet_confidence_evaluations.count).to eq(1)
    expect(response).to redirect_to(project_facet_confidence_evaluation_path(project, evaluation))
  end

  it "offers the #4323 collection link and routes its POST to the bound collection" do # @spec FACET-CONFIDENCE-024
    parent = create(:issue, project: project, github_number: 4323, paid_state: "in_progress")
    collection = create(:issue, project: project, parent_issue: parent, github_number: 4662, paid_state: "in_progress")
    measurement = create(:issue, project: project, parent_issue: parent, github_number: 4661, paid_state: "in_progress")
    create(:issue_dependency, issue: measurement, depends_on_issue: collection)
    create(:issue_dependency, issue: parent, depends_on_issue: collection)
    create(:issue_dependency, issue: parent, depends_on_issue: measurement)
    merged_pr_for!(parent_issue: parent, number: 4324)
    merged_pr_for!(parent_issue: collection, number: 4664)
    typed_collection_notification!(parent:, collection:)
    entry = entry_id(Inbox::Queue::PARTIAL_CLOSEOUT_KIND, parent)

    get inbox_entry_path(entry, project_id: project.id, kind: Inbox::Queue::PARTIAL_CLOSEOUT_KIND)

    expect(response.body).to include("Start reference collection", "Reference collection is owned by #4662")
    post project_facet_confidence_evaluations_path(project), params: { issue_id: parent.id }

    evaluation = parent.facet_confidence_evaluations.sole
    expect(response).to redirect_to(project_facet_confidence_evaluation_path(project, evaluation))
    expect(evaluation).to have_attributes(collection_issue: collection, collection_prerequisite_identity: "collection-4662")
    expect(measurement.reload.github_state).to eq("open")
  end

  context "when collection is entered through its typed child notification" do
    let(:parent) { create(:issue, project:, github_number: 4323, paid_state: "in_progress") }
    let(:collection) { create(:issue, project:, parent_issue: parent, github_number: 4662, paid_state: "in_progress") }
    let(:notification) { typed_collection_notification!(parent:, collection:) }

    before do
      merged_pr_for!(parent_issue: parent, number: 4324)
      merged_pr_for!(parent_issue: collection, number: 4664)
      notification
    end

    # @spec FACET-CONFIDENCE-024
    it "starts one parent-bound collection and resumes it from either entry" do
      post project_facet_confidence_evaluations_path(project), params: { issue_id: collection.id }

      evaluation = FacetConfidenceEvaluation.where(project:).sole
      expect(evaluation).to have_attributes(issue: parent, collection_issue: collection)
      expect(response).to redirect_to(project_facet_confidence_evaluation_path(project, evaluation))

      post project_facet_confidence_evaluations_path(project), params: { issue_id: parent.id }

      expect(FacetConfidenceEvaluation.where(project:).pluck(:id)).to eq([ evaluation.id ])
      expect(response).to redirect_to(project_facet_confidence_evaluation_path(project, evaluation))
    end

    # @spec FACET-CONFIDENCE-024
    it "finds the parent generation when rendering the child escalation" do
      post project_facet_confidence_evaluations_path(project), params: { issue_id: parent.id }
      evaluation = parent.facet_confidence_evaluations.sole

      escalation = FacetConfidence::CloseoutEvaluation::InboxEscalation.for(notification)

      expect(escalation.evaluation).to eq(evaluation)
      expect(escalation.action_label(actor: owner)).to eq("Resume evaluation")
    end

    # @spec FACET-CONFIDENCE-024
    it "renders the parent generation and source on the child start form" do
      post project_facet_confidence_evaluations_path(project), params: { issue_id: parent.id }
      evaluation = parent.facet_confidence_evaluations.sole

      get new_project_facet_confidence_evaluation_path(project, issue_id: collection.id)

      expect(response.body).to include("A review is already in progress",
        project_facet_confidence_evaluation_path(project, evaluation))
      form = Nokogiri::HTML(response.body)
      expect(form.at_css('input[name="issue_id"]')["value"]).to eq(parent.id.to_s)
    end

    # @spec FACET-CONFIDENCE-024
    it "does not create a child generation after the typed notification resolves" do
      revision = record_closeout_assessment!(work_item: parent)
      metadata = notification.metadata.deep_dup
      metadata.fetch("prerequisites").sole["source_revision"] = revision
      notification.update!(metadata:)
      post project_facet_confidence_evaluations_path(project), params: { issue_id: parent.id }
      evaluation = parent.facet_confidence_evaluations.sole
      label_all!(evaluation)
      post freeze_project_facet_confidence_evaluation_path(project, evaluation)
      expect(notification.reload.resolved_at).to be_present
      expect(notification.metadata["released_by"]).to eq("facet_confidence_evaluation")

      expect {
        post project_facet_confidence_evaluations_path(project), params: { issue_id: collection.id }
      }.not_to change(FacetConfidenceEvaluation, :count)
      expect(parent.facet_confidence_evaluations.pluck(:id)).to eq([ evaluation.id ])
      expect(collection.facet_confidence_evaluations).to be_empty
    end

    context "when collection and generic evidence reconcile a mixed prerequisite" do
      let(:evaluation) { parent.facet_confidence_evaluations.sole }

      before do
        revision = record_closeout_assessment!(work_item: parent)
        occurrence = notification.metadata.fetch("prerequisites").sole.merge("source_revision" => revision)
        notification.update!(metadata: notification.metadata.merge("prerequisites" => [ occurrence ]))
        post project_facet_confidence_evaluations_path(project), params: { issue_id: parent.id }
        notification.update!(metadata: { "prerequisites" => [ occurrence,
          { "identity" => "run-log", "criterion" => "Attach run log",
            "source_issue_number" => parent.github_number, "source_revision" => revision }
        ] })
        label_all!(evaluation)
        post freeze_project_facet_confidence_evaluation_path(project, evaluation)
      end

      # @spec FACET-CONFIDENCE-024
      it "keeps the child entry bound to its parent generation" do
        expect(notification.reload).to be_active
        PartialCloseouts::SubmitEvidence.call(notification:, actor: owner,
          prerequisite_identity: "run-log", evidence_url: "https://example.com/run-log",
          explanation: "The run log is attached.")
        PartialCloseouts::ReconcileEvidence.call(notification:, prerequisite_identity: "run-log",
          evidence_url: "https://example.com/run-log", explanation: "The run log is attached.", outcome: "sufficient")
        expect(notification.reload.resolved_at).to be_present
        expect(notification.metadata["released_by"]).to eq("reconciled_evidence")

        expect {
          post project_facet_confidence_evaluations_path(project), params: { issue_id: collection.id }
        }.not_to change(FacetConfidenceEvaluation, :count)
        expect(collection.facet_confidence_evaluations).to be_empty
        expect(response).to redirect_to(new_project_facet_confidence_evaluation_path(project, issue_id: parent.id))
        expect(flash[:alert]).to include("blocked until its recorded prerequisites resolve")
      end
    end

    # @spec FACET-CONFIDENCE-024
    it "refuses a child entry whose typed source no longer exists" do
      metadata = notification.metadata.deep_dup
      metadata.fetch("prerequisites").sole["source_issue_number"] = 999_999
      notification.update!(metadata:)

      expect {
        post project_facet_confidence_evaluations_path(project), params: { issue_id: collection.id }
      }.not_to change(FacetConfidenceEvaluation, :count)
      expect(response).to have_http_status(:not_found)
    end

    # @spec FACET-CONFIDENCE-022 FACET-CONFIDENCE-024
    it "renders generic remediation instead of an unusable evaluation action for an unrelated typed source" do
      unrelated_source = create(:issue, project:, github_number: 9_999, paid_state: "in_progress")
      metadata = notification.metadata.deep_dup
      metadata.fetch("prerequisites").sole["source_issue_number"] = unrelated_source.github_number
      notification.update!(metadata:)
      action_entry_id = entry_id(Inbox::Queue::ACTION_REQUIRED_KIND, notification)

      get inbox_entry_path(action_entry_id, project_id: project.id, kind: Inbox::Queue::ACTION_REQUIRED_KIND)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Remediation Required")
      expect(response.body).not_to include("Independent evaluation needed", "Start evaluation")
    end
  end

  it "falls back to normal Start only when no collection target exists" do # @spec FACET-CONFIDENCE-024
    post project_facet_confidence_evaluations_path(project), params: { issue_id: issue.id }

    evaluation = issue.facet_confidence_evaluations.sole
    expect(response).to redirect_to(project_facet_confidence_evaluation_path(project, evaluation))
    expect(evaluation.collection_issue).to be_nil
  end

  it "does not fall back when the collection admission check fails" do # @spec FACET-CONFIDENCE-024
    parent = create(:issue, project: project, github_number: 4323, paid_state: "in_progress")
    collection = create(:issue, project: project, parent_issue: parent, github_number: 4662, paid_state: "manual_review")
    merged_pr_for!(parent_issue: parent, number: 4324)
    typed_collection_notification!(parent:, collection:)

    post project_facet_confidence_evaluations_path(project), params: { issue_id: parent.id }

    expect(response).to redirect_to(new_project_facet_confidence_evaluation_path(project, issue_id: parent.id))
    expect(flash[:alert]).to include("waiting for a human decision")
    expect(parent.facet_confidence_evaluations).to be_empty
  end

  it "shows the current-generation banner on the start screen while the recorded revision holds" do
    evaluation = start_evaluation!

    get new_project_facet_confidence_evaluation_path(project, issue_id: issue.id)

    expect(response.body).to include("A review is already in progress", "Continue review",
      project_facet_confidence_evaluation_path(project, evaluation))
  end

  it "starts from a typed Action Required escalation while preserving Inbox context" do
    notification = create(:notification, :error, account:, subject: issue,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      title: "Remediation Required", description: "Independent maintainers have entered and frozen the blinded reference judgments.",
      metadata: { "workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW })
    action_entry_id = entry_id(Inbox::Queue::ACTION_REQUIRED_KIND, notification)

    get inbox_entry_path(action_entry_id, project_id: project.id, kind: Inbox::Queue::ACTION_REQUIRED_KIND, sort: "newest")

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Independent evaluation needed", "independently reviews each frozen test case")
    expect(response.body).to include("0 of 8 judgments recorded; 8 remaining.")
    expect(response.body).to include("Start evaluation")
    expect(response.body).not_to include("Remediation Required")
    expect(response.body).not_to include("Independent maintainers have entered and frozen the blinded reference judgments.")

    post project_facet_confidence_evaluations_path(project), params: {
      issue_id: issue.id, inbox_kind: Inbox::Queue::ACTION_REQUIRED_KIND, inbox_sort: "newest", inbox_entry_id: action_entry_id
    }
    evaluation = issue.facet_confidence_evaluations.sole

    expect(response).to redirect_to(project_facet_confidence_evaluation_path(project, evaluation,
      inbox_kind: Inbox::Queue::ACTION_REQUIRED_KIND, inbox_sort: "newest", inbox_entry_id: action_entry_id))
  end

  it "shows state-specific typed escalation progress and actions" do
    notification = create(:notification, :error, account:, subject: issue,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      title: "Remediation Required", description: "Internal closeout prose.",
      metadata: { "workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW })
    action_entry_id = entry_id(Inbox::Queue::ACTION_REQUIRED_KIND, notification)
    evaluation = start_evaluation!

    get inbox_entry_path(action_entry_id, project_id: project.id, kind: Inbox::Queue::ACTION_REQUIRED_KIND)
    expect(response.body).to include("Resume evaluation", "0 of 8 judgments recorded; 8 remaining.")

    label!(evaluation, evaluation.corpus.find_case("FC-CORPUS-01"))
    get inbox_entry_path(action_entry_id, project_id: project.id, kind: Inbox::Queue::ACTION_REQUIRED_KIND)
    expect(response.body).to include("Continue judging", "1 of 8 judgments recorded; 7 remaining.")

    evaluation.corpus.cases.drop(1).each { |corpus_case| label!(evaluation, corpus_case) }
    get inbox_entry_path(action_entry_id, project_id: project.id, kind: Inbox::Queue::ACTION_REQUIRED_KIND)
    expect(response.body).to include("Freeze judgments", "8 of 8 judgments recorded; 0 remaining.")
  end

  it "starts the current corpus generation when the latest evaluation uses an older digest" do
    action_entry_id = entry_id(Inbox::Queue::ACTION_REQUIRED_KIND, typed_evaluation_notification!)
    historical = start_evaluation!
    historical.update!(corpus_digest: "older-corpus-digest")

    get inbox_entry_path(action_entry_id, project_id: project.id, kind: Inbox::Queue::ACTION_REQUIRED_KIND)

    expect(response.body).to include("Start evaluation")
    expect(response.body).not_to include("Resume evaluation")

    get new_project_facet_confidence_evaluation_path(project, issue_id: issue.id)

    expect(response.body).to include("Start review")
    expect(response.body).not_to include("A review is already in progress", "Continue review")

    post project_facet_confidence_evaluations_path(project), params: { issue_id: issue.id }

    current = issue.facet_confidence_evaluations.where.not(id: historical.id).sole
    expect(current.corpus_digest).to eq(FacetConfidence::Corpus.new(
      path: FacetConfidence::CloseoutEvaluationPacket::MANIFEST_PATH
    ).content_digest)
    expect(response).to redirect_to(project_facet_confidence_evaluation_path(project, current))
  end

  # The stale-reconciliation recovery route: once the closeout's recorded
  # source revision moves, the typed Inbox entry offers Start for a new
  # evaluation generation instead of linking only the stale frozen report.
  it "starts a new evaluation generation after the recorded source revision moved" do # @spec FACET-CONFIDENCE-023
    action_entry_id = entry_id(Inbox::Queue::ACTION_REQUIRED_KIND, typed_evaluation_notification!)
    stale = start_evaluation!
    label_all!(stale)
    post freeze_project_facet_confidence_evaluation_path(project, stale)

    get inbox_entry_path(action_entry_id, project_id: project.id, kind: Inbox::Queue::ACTION_REQUIRED_KIND)
    expect(response.body).to include("View completed evaluation")

    recorded_revision = record_closeout_assessment!

    get inbox_entry_path(action_entry_id, project_id: project.id, kind: Inbox::Queue::ACTION_REQUIRED_KIND)
    expect(response.body).to include("Start evaluation")
    expect(response.body).not_to include("View completed evaluation")

    get new_project_facet_confidence_evaluation_path(project, issue_id: issue.id)
    expect(response.body).to include("Start review")
    expect(response.body).not_to include("A review is already in progress")

    post project_facet_confidence_evaluations_path(project), params: { issue_id: issue.id }

    current = issue.facet_confidence_evaluations.where.not(id: stale.id).sole
    expect(current.source_revision).to eq(recorded_revision)
    expect(stale.reload).to be_frozen
    expect(response).to redirect_to(project_facet_confidence_evaluation_path(project, current))
  end

  it "offers a view-only evaluation to an operator who is not its judge" do
    notification = create(:notification, :error, account:, subject: issue,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      title: "Remediation Required", description: "Internal closeout prose.",
      metadata: { "workflow" => FacetConfidence::CloseoutEvaluation::InboxEscalation::WORKFLOW })
    action_entry_id = entry_id(Inbox::Queue::ACTION_REQUIRED_KIND, notification)
    evaluation = start_evaluation!
    sign_in member

    get inbox_entry_path(action_entry_id, project_id: project.id, kind: Inbox::Queue::ACTION_REQUIRED_KIND)

    expect(response.body).to include("View evaluation", project_facet_confidence_evaluation_path(project, evaluation))
    expect(response.body).not_to include("Resume evaluation", "Continue judging", "Freeze judgments")

    get project_facet_confidence_evaluation_path(project, evaluation)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Only the operator who started this evaluation can record judgments.")
    expect(response.body).not_to include("Save judgment", "Skip case", "Finish and freeze reference set")
  end

  it "refuses to start for an originating work item outside the project" do
    other_project = create(:project, account: account, created_by: owner)
    other_issue = create(:issue, project: other_project, github_number: 99)

    post project_facet_confidence_evaluations_path(project), params: { issue_id: other_issue.id }

    expect(response).to have_http_status(:not_found)
    expect(other_issue.facet_confidence_evaluations).to be_empty
  end

  it "hides frozen expectations and shapes from the labeling screen until the reference set is frozen" do
    evaluation = start_evaluation!
    label!(evaluation, evaluation.corpus.find_case("FC-CORPUS-01"))

    get project_facet_confidence_evaluation_path(project, evaluation)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Case FC-CORPUS-02")
    expect(response.body).not_to include("provisional_direction")
    expect(response.body).not_to include("boundary_79_80")
    expect(response.body).not_to include("Tentative exploration is not explicit direction")
    expect(response.body).to include("Answers stay hidden until you freeze")
  end

  it "falls back to the next pending case for a case id outside the corpus" do
    evaluation = start_evaluation!
    label!(evaluation, evaluation.corpus.find_case("FC-CORPUS-01"))

    get project_facet_confidence_evaluation_path(project, evaluation, case_id: "FC-CORPUS-99")

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Case FC-CORPUS-02")
    expect(response.body).not_to include("Every case is judged")
  end

  it "shows the judge's own saved judgment for save/resume without revealing it to other members" do
    evaluation = start_evaluation!
    label!(evaluation, evaluation.corpus.find_case("FC-CORPUS-01"),
      reason: "quoth-the-raven-reason")

    get project_facet_confidence_evaluation_path(project, evaluation, case_id: "FC-CORPUS-01")
    expect(response.body).to include("quoth-the-raven-reason")

    sign_in member
    get project_facet_confidence_evaluation_path(project, evaluation, case_id: "FC-CORPUS-01")

    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("quoth-the-raven-reason")
  end

  it "records judgments, freezes the reference set, and shows the compiled report" do
    evaluation = start_evaluation!
    label_all!(evaluation)

    post freeze_project_facet_confidence_evaluation_path(project, evaluation)

    expect(evaluation.reload).to be_frozen
    expect(response).to redirect_to(project_facet_confidence_evaluation_path(project, evaluation))
    follow_redirect!

    expect(response.body).to include("Reference set frozen")
    expect(response.body).to include("FC-CORPUS-01")
    expect(response.body).to include("Frozen expectations")
    expect(response.body).not_to include("Execute reviewer")
  end

  it "lets the sole judge append and inspect post-freeze corrections from the report" do
    evaluation = start_evaluation!
    label_all!(evaluation)
    post freeze_project_facet_confidence_evaluation_path(project, evaluation)

    corpus_case = evaluation.corpus.find_case("FC-CORPUS-01")
    post revise_project_facet_confidence_evaluation_path(project, evaluation),
      params: { case_id: corpus_case.fetch("id"), **judgment_params(corpus_case, reason: "Corrected after review.") }

    expect(response).to redirect_to(project_facet_confidence_evaluation_path(project, evaluation))
    expect(evaluation.labels.find_by!(case_id: corpus_case.fetch("id")).revisions).to have_attributes(count: 1)

    follow_redirect!

    expect(response.body).to include("Append correction")
    expect(response.body).to include("Corrections")
    expect(response.body).to include("Corrected after review.")
  end

  it "rejects labeling by anyone other than the operator who started the evaluation" do
    evaluation = start_evaluation!
    sign_in member

    label!(evaluation, evaluation.corpus.find_case("FC-CORPUS-01"))

    expect(response).to redirect_to(root_path)
    expect(evaluation.labels).to be_empty
  end

  it "validates project ownership on direct links (tenant isolation)" do
    evaluation = start_evaluation!
    outsider = create(:user, :owner, account: create(:account))
    sign_in outsider

    get project_facet_confidence_evaluation_path(project, evaluation)

    expect(response).to have_http_status(:not_found)
  end

  it "returns to the validated originating Inbox context and ignores arbitrary return URLs" do
    evaluation = start_evaluation!

    get project_facet_confidence_evaluation_path(project, evaluation,
      inbox_kind: "partial_closeout", inbox_sort: "newest", inbox_entry_id: "unknown",
      return_to: "https://evil.example.com/steal")

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("/inbox?kind=partial_closeout&amp;project_id=#{project.id}&amp;sort=newest")
  end

  # @spec FACET-CONFIDENCE-020
  it "uses action-oriented copy for the partial-closeout evaluation entry point" do
    start_link = new_project_facet_confidence_evaluation_path(project, issue_id: issue.id,
      inbox_entry_id: entry_id(Inbox::Queue::PARTIAL_CLOSEOUT_KIND, issue), inbox_kind: Inbox::Queue::PARTIAL_CLOSEOUT_KIND)

    get inbox_entry_path(entry_id(Inbox::Queue::PARTIAL_CLOSEOUT_KIND, issue),
      project_id: project.id, kind: Inbox::Queue::PARTIAL_CLOSEOUT_KIND)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include(start_link.gsub("&", "&amp;"))
    expect(response.body).to include("Review readiness judgments")
    expect(response.body).not_to include("RDR-070")
    expect(response.body).not_to include("operator-runbook.md")

    get start_link

    expect(response.body).to include("Review readiness judgments")
    expect(response.body).to include("Start review")
    expect(response.body).to include("Starting the review assigns you as the only person who can record and")
    expect(response.body).to include("Technical details")
    expect(response.body).not_to include("RDR-070")
  end

  # @spec FACET-CONFIDENCE-020
  it "uses action-oriented copy on the evaluation detail screen" do
    evaluation = start_evaluation!
    get project_facet_confidence_evaluation_path(project, evaluation)

    expect(response.body).to include("Review readiness judgments")
    expect(response.body).not_to include("RDR-070")
    expect(response.body).not_to include("Facet-confidence closeout evaluation")
  end

  # @spec FACET-CONFIDENCE-020
  it "hides internal design-record identifiers once the evaluation reaches report state" do
    evaluation = start_evaluation!
    label_all!(evaluation)
    post freeze_project_facet_confidence_evaluation_path(project, evaluation)

    get project_facet_confidence_evaluation_path(project, evaluation)

    expect(response.body).to include("Review readiness judgments")
    expect(response.body).not_to include("RDR-070")
    expect(evaluation.reload.report_markdown).not_to include("RDR-070")
    expect(evaluation.report_markdown).to include("Facet-Confidence Closeout Evaluation Report")
  end

  # @spec FACET-CONFIDENCE-020
  it "hides the internal identifier in a persisted report from before the copy change" do
    evaluation = start_evaluation!
    label_all!(evaluation)
    post freeze_project_facet_confidence_evaluation_path(project, evaluation)
    evaluation.update!(report_markdown: "# RDR-070 Facet-Confidence Closeout Evaluation Report\n\nRecorded evidence.")

    get project_facet_confidence_evaluation_path(project, evaluation)

    expect(response.body).to include("Facet-Confidence Closeout Evaluation Report")
    expect(response.body).not_to include("RDR-070")
    expect(evaluation.reload.report_markdown).to include("RDR-070")
  end

  # @spec FACET-CONFIDENCE-020
  it "resumes the persisted evaluation from the partial-closeout Inbox item" do
    evaluation = start_evaluation!
    get inbox_entry_path(entry_id(Inbox::Queue::PARTIAL_CLOSEOUT_KIND, issue),
      project_id: project.id, kind: Inbox::Queue::PARTIAL_CLOSEOUT_KIND)

    expect(response.body).to include(project_facet_confidence_evaluation_path(project, evaluation))

    label_all!(evaluation)
    post freeze_project_facet_confidence_evaluation_path(project, evaluation)
    get inbox_entry_path(entry_id(Inbox::Queue::PARTIAL_CLOSEOUT_KIND, issue),
      project_id: project.id, kind: Inbox::Queue::PARTIAL_CLOSEOUT_KIND)

    expect(response.body).to include("Open evaluation and report")
  end

  it "keeps the entry point blocked while the closeout records an unresolved prerequisite" do
    prerequisite = create(:issue, project: project, github_number: 41, github_state: "open")
    create(:issue_dependency, issue: issue, depends_on_issue: prerequisite)

    get inbox_entry_path(entry_id(Inbox::Queue::PARTIAL_CLOSEOUT_KIND, issue),
      project_id: project.id, kind: Inbox::Queue::PARTIAL_CLOSEOUT_KIND)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Evaluation is not ready")
    expect(response.body).to include("#41")
    expect(response.body).not_to include("/facet_confidence_evaluations/new")
  end
end
