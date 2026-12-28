# frozen_string_literal: true

require "rails_helper"

RSpec.describe Issues::RequestContinuation do # @spec PARTIAL-CLOSEOUT-003 @spec PARTIAL-CLOSEOUT-004 @spec PARTIAL-CLOSEOUT-008
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:project) { create(:project, account: account, created_by: user, owner: "acme", repo: "alpha") }
  let(:issue) { create(:issue, project: project, github_state: "open", paid_state: "in_progress") }
  let(:reason) { "The merged PR intentionally deferred the remaining work; audit it now." }

  def merged_partial_pr(number:)
    create(
      :issue,
      :pull_request,
      project: project,
      github_number: number,
      github_state: "closed",
      pr_review_phase: "merged",
      parent_issue_id: issue.id,
      created_at: 2.days.ago
    )
  end

  def request_continuation(actor: user, issue: self.issue, reason: self.reason)
    described_class.call(issue: issue, actor: actor, reason: reason)
  end

  # Assessment-only runs must not inherit the factory's fabricated PR: an
  # unsynced PR independently and correctly blocks continuation admission.
  def record_acceptance_audit(criteria:, gaps: [])
    run = create(:agent_run, :completed, project:, issue:, goal: "analyze_issue",
      pull_request_url: nil, pull_request_number: nil)
    inventory = criteria.map do |criterion|
      { "id" => PartialCloseouts::Assessment.inventory_id(issue:,
        intent_revision: PartialCloseouts::Assessment.intent_revision_for(issue), criterion: criterion.fetch("criterion")),
        "criterion" => criterion.fetch("criterion") }
    end
    run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(run, {
      "criterion_inventory" => inventory,
      "criterion_inventory_source_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "criteria" => criteria, "gaps" => gaps
    }) })
  end

  describe "success" do
    it "persists the authorization and queues exactly one continuation run" do
      merged_partial_pr(number: 12)

      result = request_continuation

      expect(result.success?).to be(true)
      request = result.request
      expect(request.requested_by).to eq(user)
      expect(request.reason).to eq(reason)
      expect(request.evidence_digest).to eq(Issues::CloseoutEvidence.call(issue).digest)
      expect(request.evidence["merged_prs"].map { |pr| pr["number"] }).to contain_exactly(12)

      run = result.agent_run
      expect(run.status).to eq("queued")
      expect(run.goal).to eq("create_pr")
      expect(run.trigger_type).to eq("manual")
      expect(run.continuation_request_id).to eq(request.id)
      expect(run.initiating_user).to eq(user)
    end

    # @spec PARTIAL-CLOSEOUT-075
    it "refuses supplemental evidence that would supply continuation authority" do
      merged_partial_pr(number: 12)

      expect {
        described_class.call(
          issue:, actor: user, reason:,
          evidence_context: { "remaining_work" => { "criterion" => "dispatch" }, closeout_policy_signature: "forged" }
        )
      }.to raise_error(ArgumentError, /closeout_policy_signature/)
      expect(IssueContinuationRequest.where(issue:)).to be_empty
    end

    # @spec PARTIAL-CLOSEOUT-075
    it "retains supplemental evidence beside the derived continuation authority" do
      merged_partial_pr(number: 12)

      result = described_class.call(
        issue:, actor: user, reason:, evidence_context: { remaining_work: { criterion: "dispatch" } }
      )

      expect(result.request.evidence).to include(
        "continuation_mode" => "implementation", "remaining_work" => { "criterion" => "dispatch" }
      )
      expect(result.request.evidence["merged_prs"].map { |pr| pr["number"] }).to contain_exactly(12)
    end

    it "enqueues ProcessRunQueueJob" do
      merged_partial_pr(number: 12)

      expect { request_continuation }.to have_enqueued_job(ProcessRunQueueJob)
    end

    it "records an audit event" do
      merged_partial_pr(number: 12)

      request_continuation

      event = account.account_activity_events.where(action: "issue.continuation_requested").last
      expect(event).to be_present
      expect(event.actor).to eq(user)
      expect(event.subject).to eq(issue)
    end

    it "allows legacy resolved evidence to continue after a fresh audit finds unmet work" do # @spec PARTIAL-CLOSEOUT-037
      merged_partial_pr(number: 12)
      evidence = Issues::CloseoutEvidence.call(issue)
      issue.update!(
        closeout_resolved_at: 1.day.ago,
        closeout_resolution_digest: evidence.digest,
        closeout_resolved_by: user
      )
      record_acceptance_audit(
        criteria: [ { "criterion" => "the remaining work", "state" => "unmet" } ],
        gaps: [ { "criterion" => "the remaining work", "kind" => "agent", "title" => "Finish the work" } ]
      )

      result = request_continuation

      expect(result).to be_success
      expect(result.agent_run).to be_queued
      expect(issue.reload).not_to be_closeout_resolved
    end

    it "allows legacy resolved evidence to continue after a fresh audit is unknown" do # @spec PARTIAL-CLOSEOUT-037
      merged_partial_pr(number: 12)
      evidence = Issues::CloseoutEvidence.call(issue)
      issue.update!(
        closeout_resolved_at: 1.day.ago,
        closeout_resolution_digest: evidence.digest,
        closeout_resolved_by: user
      )
      record_acceptance_audit(criteria: [ { "criterion" => "the remaining work", "state" => "unknown" } ])

      result = request_continuation

      expect(result).to be_success
      expect(result.agent_run).to be_queued
      expect(issue.reload).not_to be_closeout_resolved
    end
  end

  describe "idempotency across double-clicks, replay, and concurrent requests" do
    # @spec QUEUE-TIER-007
    it "gives an operator join scheduling priority without replacing an automatic audit" do
      merged_partial_pr(number: 12)
      project.update!(auto_pick_enabled: true)
      automatic = Issues::RequestAcceptanceAudit.call(issue:, actor: user, origin: :automatic)
      expect(automatic).to be_success
      original = automatic.agent_run.attributes.slice("trigger_type", "auto_pick", "runner_id", "external_metadata")
      evidence = automatic.request.evidence.deep_dup

      result = Issues::RequestAcceptanceAudit.call(issue:, actor: user)

      expect(result).to be_success
      expect(result.request.id).to eq(automatic.request.id)
      expect(result.agent_run.id).to eq(automatic.agent_run.id)
      expect(result.agent_run.reload.queue_priority_tier).to eq(:manual)
      expect(result.agent_run.queue_priority_label).to eq("1 - Operator-requested audit")
      expect(result.agent_run.attributes.slice(*original.keys)).to eq(original)
      expect(result.request.reload.evidence).to eq(evidence)
      expect(issue.agent_runs.count).to eq(1)
    end

    # @spec QUEUE-TIER-007
    it "keeps an automatic join at its existing audit priority" do
      merged_partial_pr(number: 12)
      project.update!(auto_pick_enabled: true)
      first = Issues::RequestAcceptanceAudit.call(issue:, actor: user, origin: :automatic)
      expect(first).to be_success

      result = Issues::RequestAcceptanceAudit.call(issue:, actor: user, origin: :automatic)

      expect(result.agent_run.id).to eq(first.agent_run.id)
      expect(result.agent_run.queue_priority_tier).to eq(:auto_pick)
      expect(issue.agent_runs.count).to eq(1)
    end

    it "returns the existing open request without queueing a second run" do
      merged_partial_pr(number: 12)
      first = request_continuation

      second = request_continuation

      expect(second.success?).to be(true)
      expect(second.request.id).to eq(first.request.id)
      expect(second.agent_run.id).to eq(first.agent_run.id)
      expect(issue.agent_runs.count).to eq(1)
    end

    it "rescues the unique-index race and reports the existing request" do
      merged_partial_pr(number: 12)
      existing = create(:issue_continuation_request, issue: issue, project: project, requested_by: user)
      # First lookup misses (simulating a concurrent insert landing between
      # the pre-check and the insert); the rescue path re-queries and finds it.
      allow(IssueContinuationRequest).to receive(:open_for_issue).and_return(nil, existing)
      expect(IssueContinuationRequest).to receive(:create!).and_call_original

      result = request_continuation

      expect(result.success?).to be(true)
      expect(result.request.id).to eq(existing.id)
    end

    it "refuses rather than reusing an open acceptance-audit request" do
      merged_partial_pr(number: 12)
      audit = Issues::RequestAcceptanceAudit.call(issue: issue, actor: user)

      result = request_continuation(reason: "Continue the remaining implementation now.")

      expect(result.success?).to be(false)
      expect(result.code).to eq(:conflicting_open_request)
      expect(result.message).to include("acceptance audit")
      expect(issue.agent_runs.count).to eq(1)
      expect(audit.request.reload.status).to eq("queued")
    end
  end

  describe "refusals" do
    it "refuses continuation admission while GitHub closure is in flight" do # @spec PARTIAL-CLOSEOUT-006
      merged_partial_pr(number: 12)
      issue.update!(closeout_closing_at: Time.current)

      result = request_continuation

      expect(result.code).to eq(:closeout_closing)
      expect(result.message).to include("closure is in progress")
      expect(issue.agent_runs).to be_empty
    end

    it "ignores an abandoned closing marker after its bounded lifetime" do # @spec PARTIAL-CLOSEOUT-006
      merged_partial_pr(number: 12)
      issue.update!(closeout_closing_at: Issue::CLOSEOUT_CLOSING_TTL.ago - 1.second)

      result = request_continuation

      expect(result).to be_success
    end

    it "refuses an issue without closeout evidence" do
      result = request_continuation

      expect(result.success?).to be(false)
      expect(result.code).to eq(:not_stalled)
      expect(result.message).to include("no terminal closeout evidence")
      expect(issue.agent_runs).to be_empty
      expect(IssueContinuationRequest.count).to eq(0)
    end

    it "keeps a current accepted legacy resolution on the GitHub closure path" do # @spec PARTIAL-CLOSEOUT-037
      merged_partial_pr(number: 12)
      evidence = Issues::CloseoutEvidence.call(issue)
      issue.update!(
        closeout_resolved_at: 1.day.ago,
        closeout_resolution_digest: evidence.digest,
        closeout_resolved_by: user
      )
      record_acceptance_audit(criteria: [ { "criterion" => "the work", "state" => "satisfied" } ])

      result = request_continuation

      expect(result.code).to eq(:not_stalled)
      expect(result.message).to include("already resolved complete")
      expect(issue.agent_runs.where(status: "queued")).to be_empty
    end

    it "refuses a paused issue without bypassing the pause" do
      merged_partial_pr(number: 12)
      issue.update_columns(paused: true)

      result = request_continuation

      expect(result.code).to eq(:operator_pause)
      expect(result.message).to include("paused")
    end

    it "refuses a skip-labeled issue" do
      merged_partial_pr(number: 12)
      skip_label = project.effective_auto_pick_skip_labels.first || "paid:skip"
      issue.update!(labels: [ skip_label ])

      result = request_continuation

      expect(result.code).to eq(:operator_pause)
      expect(result.message).to include(skip_label)
    end

    it "refuses a needs-input issue" do
      merged_partial_pr(number: 12)
      issue.update!(paid_state: "needs_input")

      result = request_continuation

      expect(result.code).to eq(:operator_pause)
      expect(result.message).to include("needs input")
    end

    it "refuses a manual-review issue" do
      merged_partial_pr(number: 12)
      issue.update!(paid_state: "manual_review", manual_review_reason: "parked")

      result = request_continuation

      expect(result.code).to eq(:operator_pause)
    end

    it "refuses while the project is explicitly paused" do
      merged_partial_pr(number: 12)
      project.update!(paused: true)

      result = request_continuation

      expect(result.code).to eq(:operator_pause)
    end

    it "refuses when an unmet prerequisite blocks the issue and names it" do
      merged_partial_pr(number: 12)
      blocker = create(:issue, project: project, github_state: "open", github_number: 44)
      create(:issue_dependency, issue: issue, depends_on_issue: blocker)

      result = request_continuation

      expect(result.code).to eq(:unmet_prerequisites)
      expect(result.message).to include("#44")
    end

    it "refuses an untrusted creator's issue" do
      merged_partial_pr(number: 12)
      issue.update!(github_creator_login: "random-stranger")

      result = request_continuation

      expect(result.code).to eq(:untrusted)
    end

    it "refuses when a run is already in flight for the issue" do
      merged_partial_pr(number: 12)
      create(:agent_run, :queued, project: project, issue: issue, goal: "create_pr")

      result = request_continuation

      expect(result.code).to eq(:run_in_flight)
    end

    it "refuses when a feature-intent release gate holds the issue" do
      merged_partial_pr(number: 12)
      feature = create(:feature_intent, project: project, status: "approved_waiting_for_merge")
      create(:feature_intent_issue, feature_intent: feature, issue: issue)

      result = request_continuation

      expect(result.code).to eq(:feature_held)
      expect(result.message).to include("Feature intent")
    end

    it "refuses when an active issue-analysis backoff holds the issue" do
      merged_partial_pr(number: 12)
      issue.update_columns(
        issue_analysis_next_attempt_at: 2.hours.from_now,
        issue_analysis_backoff_set_at: 1.hour.ago
      )

      result = request_continuation

      expect(result.code).to eq(:analysis_backoff)
      expect(result.message).to include("backoff")
      expect(issue.agent_runs).to be_empty
      expect(IssueContinuationRequest.count).to eq(0)
    end

    it "refuses an open native child with its exact admission reason" do # @spec PARTIAL-CLOSEOUT-030
      merged_partial_pr(number: 12)
      create(
        :issue,
        project: project,
        github_state: "open",
        paid_state: "in_progress",
        parent_issue_id: issue.id,
        github_number: 55
      )

      result = request_continuation

      expect(result.success?).to be(false)
      expect(result.code).to eq(:open_native_children)
      expect(result.message).to include("#55")
      expect(issue.agent_runs).to be_empty
      expect(IssueContinuationRequest.count).to eq(0)
    end

    it "refuses when the project budget is exhausted" do
      merged_partial_pr(number: 12)
      create(:cost_budget, :monthly, :exceeded, :hard_stop, project: project)

      result = request_continuation

      expect(result.code).to eq(:budget_exhausted)
    end

    it "refuses a blank reason" do
      merged_partial_pr(number: 12)

      result = request_continuation(reason: "  ")

      expect(result.code).to eq(:invalid_reason)
    end
  end

  describe "prompt delivery" do # @spec PARTIAL-CLOSEOUT-013
    before do
      stub_request(:get, %r{api\.github\.com/repos/.*/issues/.*/comments})
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })
    end

    it "delivers the operator's reason and evidence snapshot into the final assembled agent prompt" do
      merged_partial_pr(number: 12)

      result = request_continuation

      prompt = result.agent_run.prompt_for_issue

      expect(prompt).to include("# Continuation Context")
      expect(prompt).to include(reason)
      expect(prompt).to include("Merged pull request #12")
      expect(prompt).to include("continuation request ##{result.request.id}")
      # Standard issue, policy, and style context is preserved alongside it.
      expect(prompt).to include(issue.title)
      expect(prompt).to include("MUST pass before every commit")
    end

    it "does not alter the prompt for an ordinary (non-continuation) run on the same issue" do
      other_issue = create(:issue, project: project, github_state: "open")
      ordinary_run = create(:agent_run, project: project, issue: other_issue, goal: "create_pr")

      prompt = ordinary_run.prompt_for_issue

      expect(prompt).not_to include("Continuation Context")
    end
  end

  describe "re-arming after a consumed request" do
    it "allows a fresh deliberate continuation once the prior run finished" do
      merged_partial_pr(number: 12)
      first = request_continuation
      first.agent_run.cancel!(error: "operator cancelled")
      expect(first.request.reload.status).to eq("consumed")

      second = request_continuation(reason: "Second deliberate attempt after audit.")

      expect(second.success?).to be(true)
      expect(second.request.id).not_to eq(first.request.id)
      expect(issue.agent_runs.count).to eq(2)
    end
  end
end
