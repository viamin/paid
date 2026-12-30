# frozen_string_literal: true

require "rails_helper"

RSpec.describe Automation::Strategies::AutoReview do
  let(:strategy) { described_class.new }
  let(:project) { create(:project) }
  let(:pull_request) do
    create(:issue, :pull_request, project: project, github_number: 42, paid_state: "new")
  end
  let(:recovery_evidence) do
    { head_sha: "abc123", review_run_id: 99, review_completed_at: "2026-12-08T10:00:00Z" }
  end

  def evaluate(scan: nil)
    context = Automation::Context.build(
      record: pull_request,
      project: project,
      metadata: scan.nil? ? {} : { scan: scan }
    )
    strategy.evaluate(context)
  end

  it "is an Automation::Strategy" do
    expect(described_class.ancestors).to include(Automation::Strategy)
  end

  it "returns noop when no scan is provided" do
    expect(evaluate.to_h).to eq(decisions: [ { type: "noop" } ])
  end

  it "queues technical acceptance through the existing PR follow-up and accounting path" do # @spec AUTO-MERGE-012
    evidence = { technical_merge_blocker_followup: { head_sha: "a" * 40, entries: [] } }
    result = evaluate(scan: { issue_id: pull_request.id, pr_number: 42, phase: "ready",
      focus: "general", triggers: [ { type: "technical_merge_blocker", evidence: } ] }).to_h

    expect(result[:decisions]).to include(hash_including(type: "queue_create_pr_run",
      issue_id: pull_request.id, source_pull_request_number: 42, focus_evidence: evidence))
    expect(result[:decisions]).to include(hash_including(type: "record_pr_followup", issue_id: pull_request.id))
    expect(result[:decisions].pluck(:type)).not_to include("merge", "queue_review_run")
  end

  it "carries the consumed-approval identity through the normal follow-up decision" do # @spec TDD-PR-009
    evidence = { tdd_approval: { approved_at: "2026-12-11T07:45:21Z", test_revision_sha: "approved-tests" } }
    result = evaluate(scan: { issue_id: pull_request.id, pr_number: 42, phase: "draft",
      focus: "general", triggers: [ { type: "tdd_tests_approved", evidence: } ] }).to_h
    expect(result[:decisions]).to include(hash_including(type: "queue_create_pr_run", focus_evidence: evidence))
  end

  # @spec AUTO-MERGE-023
  it "carries stable CI failure evidence through the follow-up decision" do
    evidence = { ci_repair_evidence: Ci::RepairEvidence.call([ { name: "RSpec", conclusion: "failure" } ]), ci_repair_head_sha: "a" * 40 }
    result = evaluate(scan: { issue_id: pull_request.id, pr_number: 42, phase: "ready",
      focus: "ci_fix", triggers: [ { type: "ci_failure", evidence: } ] }).to_h
    expect(result[:decisions]).to include(hash_including(type: "queue_create_pr_run", focus_evidence: evidence.deep_symbolize_keys))
  end

  it "holds without queuing a follow-up for an owner-approved contract hold" do # @spec TDD-PR-011
    result = evaluate(scan: { issue_id: pull_request.id, pr_number: 42, phase: "draft",
      focus: "general", triggers: [ { type: "tdd_owner_approved_contract_held", owner_approved_test_contract: true } ] })

    expect(result.to_h).to eq(decisions: [ { type: "noop" } ])
  end

  describe "trigger routing" do
    # @spec PR-ESCALATION-032
    it "carries failure-streak recovery provenance into the dismissal decision" do
      result = evaluate(scan: {
        issue_id: pull_request.id, pr_number: 42,
        phase: "escalated",
        triggers: [ {
          type: "dismiss_escalation",
          owner_initiated: false,
          escalation_reason: "failure_streak",
          recovery_evidence: recovery_evidence,
          details: "Current-head review recovered"
        } ]
      })

      expect(result.to_h).to eq(decisions: [ {
        type: "dismiss_escalation",
        issue_id: pull_request.id,
        draft: false,
        owner_initiated: false,
        escalation_reason: "failure_streak",
        recovery_evidence: recovery_evidence,
        details: "Current-head review recovered"
      } ])
    end

    # @spec REVIEW-PR-009
    it "does not queue a follow-up for a terminal review environment limitation" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        triggers: [ { type: "review_environment_unavailable" } ]
      })

      expect(result.to_h).to eq(decisions: [ { type: "noop" } ])
    end

    # @spec REVIEW-PR-009
    %w[ci_failure merge_conflicts conversation_comments review_threads review_bot_threads changes_requested actionable_labels].each do |type|
      %w[draft ready].each do |phase|
        it "repairs #{type} in #{phase} despite a limited review" do
          result = evaluate(scan: {
            issue_id: pull_request.id, pr_number: 42, phase: phase,
            current_draft_review_count: 2, current_followup_count: 3,
            focus: "review_feedback",
            triggers: [ { type: "review_environment_unavailable" }, { type: type } ]
          })

          decisions = result.to_h[:decisions]
          expect(decisions).to include(hash_including(type: "queue_create_pr_run",
            issue_id: pull_request.id, source_pull_request_number: 42))
          expect(decisions.map { |decision| decision[:type] }).not_to include("queue_review_run", "merge", "mark_pr_ready")
          if phase == "draft"
            expect(decisions.first).to include(count_toward_draft_review_round: true, expected_draft_review_count: 2)
          else
            expect(decisions).to include(hash_including(type: "record_pr_followup", expected_followup_count: 3))
          end
        end
      end
    end

    # @spec REVIEW-PR-009
    %w[ready_for_owner review_goal_retry paid_agent_review_pending tdd_tests_approved].each do |type|
      it "does not treat #{type} as repair work for an unavailable environment" do
        result = evaluate(scan: {
          issue_id: pull_request.id, pr_number: 42, phase: "ready",
          triggers: [ { type: "review_environment_unavailable" }, { type: type } ]
        })

        expect(result.to_h).to eq(decisions: [ { type: "noop" } ])
      end
    end

    # @spec REVIEW-PR-009
    it "does not overlap an active review even with independent repair work" do
      result = evaluate(scan: {
        issue_id: pull_request.id, pr_number: 42, phase: "ready",
        triggers: [ { type: "review_environment_unavailable" }, { type: "ci_failure" },
          { type: "paid_agent_review_pending", active_run: true } ]
      })

      expect(result.to_h).to eq(decisions: [ { type: "noop" } ])
    end

    it "routes paid_agent_review_pending to a queue_review_run decision" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        triggers: [ { type: "paid_agent_review_pending" } ]
      })

      expect(result.to_h).to eq(
        decisions: [
          {
            type: "queue_review_run",
            issue_id: pull_request.id,
            source_pull_request_number: 42,
            focus: "general"
          }
        ]
      )
    end

    it "carries TDD rejection feedback into a test-writing revision decision" do # @spec TDD-PR-007
      feedback = { "fingerprint" => "feedback-digest", "reviews" => [ { "body" => "Add an edge case." } ] }
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "draft",
        current_draft_review_count: 0,
        focus: "tdd_test_revision",
        triggers: [ { type: "tdd_test_changes_requested", feedback: feedback } ]
      })

      expect(result.to_h[:decisions]).to include(hash_including(
        type: "queue_create_pr_run", focus: "tdd_test_revision",
        tdd_phase: "test_writing", tdd_review_feedback: feedback.deep_symbolize_keys
      ))
    end

    it "suppresses follow-up decisions while paid_agent_review_pending is outstanding (#1135)" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "draft",
        current_draft_review_count: 0,
        triggers: [
          { type: "paid_agent_review_pending" },
          { type: "ci_failure", details: [ "test-suite" ] }
        ]
      })

      types = result.to_h[:decisions].map { |d| d[:type] }
      expect(types).to include("queue_review_run")
      expect(types).not_to include("queue_create_pr_run")
    end

    it "emits neither create_pr nor followup when paid_agent is already running with other triggers" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        current_followup_count: 0,
        triggers: [
          { type: "paid_agent_review_pending", active_run: true },
          { type: "merge_conflicts", details: "PR has merge conflicts" }
        ]
      })

      types = result.to_h[:decisions].map { |d| d[:type] }
      expect(types).not_to include("queue_create_pr_run")
      expect(types).not_to include("record_pr_followup")
    end

    it "routes to create_pr when paid_agent review is pending but not running and merge_conflicts is present (#2324)" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        current_followup_count: 0,
        labels_to_remove: [],
        triggers: [
          { type: "paid_agent_review_pending" },
          { type: "merge_conflicts", details: "PR has merge conflicts" }
        ]
      })

      types = result.to_h[:decisions].map { |d| d[:type] }
      expect(types).to include("queue_create_pr_run")
      expect(types).not_to include("queue_review_run")
    end

    it "routes review_bot_review_pending to a request_review decision for the trigger login" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "draft",
        triggers: [
          { type: "review_bot_review_pending", request_login: "copilot" }
        ]
      })

      expect(result.to_h).to eq(
        decisions: [
          { type: "request_review", pr_number: 42, reviewers: [ "copilot" ] }
        ]
      )
    end

    it "suppresses follow-up decisions while review_bot_review_pending is outstanding (#1336)" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        current_followup_count: 0,
        triggers: [
          { type: "review_bot_review_pending", request_login: "copilot" },
          { type: "ci_failure", details: [ "test-suite" ] }
        ]
      })

      expect(result.to_h).to eq(
        decisions: [
          { type: "request_review", pr_number: 42, reviewers: [ "copilot" ] }
        ]
      )
    end

    it "suppresses follow-up decisions for auto-review bot pending triggers with no request login" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        current_followup_count: 0,
        triggers: [
          { type: "review_bot_review_pending", request_login: nil },
          { type: "merge_conflicts", details: "PR has merge conflicts" }
        ]
      })

      expect(result.to_h).to eq(decisions: [ { type: "noop" } ])
    end

    it "keeps follow-up decisions for posted bot feedback while review_bot_review_pending is outstanding" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        current_followup_count: 0,
        labels_to_remove: [],
        triggers: [
          { type: "review_bot_review_pending", request_login: "copilot" },
          { type: "review_bot_comments", details: [ "Please update the tests" ] }
        ]
      })

      expect(result.to_h).to eq(
        decisions: [
          { type: "request_review", pr_number: 42, reviewers: [ "copilot" ] },
          { type: "queue_create_pr_run", issue_id: pull_request.id, source_pull_request_number: 42, focus: "general" },
          { type: "record_pr_followup", issue_id: pull_request.id, labels_to_remove: [], expected_followup_count: 0 }
        ]
      )
    end

    it "emits the trigger's reviewer for manual_review_pending" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        triggers: [
          { type: "manual_review_pending", reviewer_login: "alice" }
        ]
      })

      expect(result.to_h[:decisions].first).to include(
        type: "request_review",
        reviewers: [ "alice" ]
      )
    end

    it "falls through to follow-up decisions when no review-specific trigger is present but a ci_failure is" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        current_followup_count: 0,
        labels_to_remove: [ "paid-needs-input" ],
        triggers: [ { type: "ci_failure", details: "test-suite" } ]
      })

      types = result.to_h[:decisions].map { |d| d[:type] }
      expect(types).to eq(%w[queue_create_pr_run record_pr_followup])
    end

    it "emits an escalate decision on escalate_to_owner triggers" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "escalated",
        owner_reviewer_login: "bob",
        triggers: [ { type: "escalate_to_owner", details: "paid_agent retry budget exhausted" } ]
      })

      expect(result.to_h[:decisions].first).to include(
        type: "escalate",
        pr_number: 42,
        owner_reviewer_login: "bob",
        reason: "paid_agent retry budget exhausted"
      )
    end

    it "emits a merge decision on owner_approved triggers" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        triggers: [ { type: "owner_approved" } ]
      })

      expect(result.to_h[:decisions].first).to include(
        type: "merge",
        issue_id: pull_request.id,
        pr_number: 42
      )
    end

    it "emits a request_review decision for the owner on owner_approval_stale triggers" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        owner_reviewer_login: "bob",
        triggers: [ { type: "owner_approval_stale", head_sha: "deadbeef" } ]
      })

      expect(result.to_h[:decisions]).to eq([
        { type: "request_review", pr_number: 42, reviewers: [ "bob" ],
          issue_id: pull_request.id, head_sha: "deadbeef" }
      ])
    end

    it "routes review_goal_retry to both a record_review_goal_retry and a queue_review_run decision" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "draft",
        current_review_goal_retry_count: 1,
        triggers: [ { type: "review_goal_retry" } ]
      })

      types = result.to_h[:decisions].map { |d| d[:type] }
      expect(types).to include("record_review_goal_retry", "queue_review_run")
    end

    it "suppresses retry follow-up decisions while review_bot_review_pending is outstanding" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        current_review_goal_retry_count: 1,
        current_followup_count: 0,
        triggers: [
          { type: "review_goal_retry" },
          { type: "review_bot_review_pending", request_login: "copilot" },
          { type: "ci_failure", details: [ "test-suite" ] }
        ]
      })

      types = result.to_h[:decisions].map { |d| d[:type] }
      expect(types).to include("record_review_goal_retry", "queue_review_run", "request_review")
      expect(types).not_to include("queue_create_pr_run", "record_pr_followup")
    end

    it "queues a follow-up instead of retrying review when bot has already posted feedback" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        current_review_goal_retry_count: 1,
        current_followup_count: 0,
        labels_to_remove: [],
        triggers: [
          { type: "review_goal_retry" },
          { type: "review_bot_review_pending", request_login: "copilot" },
          { type: "review_bot_threads", details: [ "Please update the tests" ] }
        ]
      })

      types = result.to_h[:decisions].map { |d| d[:type] }
      expect(types).to eq(%w[queue_create_pr_run record_pr_followup])
    end

    it "routes posted review feedback to create_pr instead of another paid_agent review" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        current_followup_count: 0,
        labels_to_remove: [],
        triggers: [
          { type: "paid_agent_review_pending" },
          { type: "review_bot_comments", details: "Latest review bot review generated comments" }
        ]
      })

      types = result.to_h[:decisions].map { |d| d[:type] }
      expect(types).to eq(%w[queue_create_pr_run record_pr_followup])
    end

    it "suppresses create_pr follow-ups while a paid_agent review is actively running, even with posted bot feedback" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        current_followup_count: 0,
        labels_to_remove: [],
        triggers: [
          { type: "paid_agent_review_pending", active_run: true },
          { type: "review_bot_comments", details: "Latest review bot review generated comments" }
        ]
      })

      types = result.to_h[:decisions].map { |d| d[:type] }
      expect(types).to eq([ "noop" ])
      expect(types).not_to include("queue_create_pr_run", "record_pr_followup")
    end

    it "marks ready on ready_for_owner triggers" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        owner_reviewer_login: "bob",
        triggers: [ { type: "ready_for_owner" } ]
      })

      expect(result.to_h[:decisions].first).to include(
        type: "mark_ready",
        issue_id: pull_request.id,
        pr_number: 42,
        owner_reviewer_login: "bob"
      )
    end

    it "queues a paid_agent review run alongside mark_ready when ready_for_owner overlaps with paid_agent_review_pending" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        owner_reviewer_login: "bob",
        triggers: [
          { type: "ready_for_owner" },
          { type: "paid_agent_review_pending" }
        ]
      })

      types = result.to_h[:decisions].map { |d| d[:type] }
      expect(types).to include("queue_review_run", "mark_ready")
    end

    it "does NOT queue a paid_agent review run when ready_for_owner overlaps with an already-running paid_agent" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        owner_reviewer_login: "bob",
        triggers: [
          { type: "ready_for_owner" },
          { type: "paid_agent_review_pending", active_run: true }
        ]
      })

      types = result.to_h[:decisions].map { |d| d[:type] }
      expect(types).to eq([ "mark_ready" ])
    end

    it "falls through to standard follow-up decisions for a scan with no triggers" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        triggers: []
      })

      expect(result.to_h[:decisions]).to eq([
        { type: "queue_create_pr_run", issue_id: pull_request.id, source_pull_request_number: 42, focus: "general" },
        { type: "record_pr_followup", issue_id: pull_request.id, labels_to_remove: [], expected_followup_count: nil }
      ])
    end

    # @spec PAGE-LOAD-FOLLOWUP-004
    it "threads the page_load_regression trigger's evidence through to the queue decision" do
      evidence = { route_name: "dashboard", route_path: "/dashboard", comparison_metric: "lcp_ms" }

      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        current_followup_count: 0,
        labels_to_remove: [],
        focus: "performance_regression",
        triggers: [ { type: "page_load_regression", details: "dashboard slowed", evidence: evidence } ]
      })

      expect(result.to_h[:decisions].first).to include(
        type: "queue_create_pr_run",
        issue_id: pull_request.id,
        source_pull_request_number: 42,
        focus: "performance_regression",
        focus_evidence: evidence
      )
    end

    # @spec PAGE-LOAD-FOLLOWUP-004
    it "omits focus_evidence for non-performance_regression focuses" do
      result = evaluate(scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "ready",
        current_followup_count: 0,
        labels_to_remove: [],
        triggers: [ { type: "ci_failure", details: "test-suite", evidence: { "route_name" => "any" } } ]
      })

      decision = result.to_h[:decisions].find { |d| d[:type] == "queue_create_pr_run" }
      expect(decision).not_to have_key(:focus_evidence)
    end
  end

  describe "#outcomes_for" do
    it "returns one outcome per known review method" do
      outcomes = strategy.outcomes_for(project: project, scan: {
        issue_id: pull_request.id,
        pr_number: 42,
        phase: "draft",
        triggers: [ { type: "paid_agent_review_pending" } ]
      })

      expect(outcomes.map(&:method)).to match_array(%i[copilot paid_agent codex ci_action manual])
      paid_agent = outcomes.find { |o| o.method == :paid_agent }
      expect(paid_agent).to be_pending
    end
  end
end
