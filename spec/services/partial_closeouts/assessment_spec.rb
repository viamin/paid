# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::Assessment do
  let(:project) { create(:project) }
  let(:issue) { create(:issue, :in_progress, project:, github_state: "open", body: "## Acceptance\n- Measure latency") }
  let(:pull_request) do
    create(:issue, :pull_request, project:, github_state: "closed", pr_review_phase: "merged", parent_issue: issue)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "preserves a legacy recorded scope larger than the extraction limit" do
    keys = Array.new(PartialCloseouts::Reconcile::MAX_GAPS + 1) { |index| "Obligation #{index}" }
    create(:agent_run, :completed, project:, issue:, reconciliation: { "assessment" => {
      "intent_revision" => described_class.intent_revision_for(issue),
      "criteria" => keys.map { |key| { "criterion" => key, "state" => "unknown" } }
    } })

    expect(described_class.recorded_scope_for(issue).size).to eq(keys.size)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "preserves an oversized union of revision-bound recorded identities" do
    keys = Array.new(PartialCloseouts::Reconcile::MAX_GAPS + 1) { |index| "Obligation #{index}" }
    revision = described_class.intent_revision_for(issue)
    [ keys[0...-1], keys.last(1) ].each do |group|
      inventory = group.map do |key|
        { "id" => described_class.inventory_id(issue:, intent_revision: revision, criterion: key), "criterion" => key }
      end
      create(:agent_run, :completed, project:, issue:, reconciliation: { "assessment" => {
        "intent_revision" => revision, "criterion_inventory" => inventory
      } })
    end

    scope = described_class.recorded_scope_for(issue)
    expect(scope.criteria).to match_array(keys)
    expect(scope.size).to eq(keys.size)
  end

  # @spec PARTIAL-CLOSEOUT-048
  it "treats a JSON null persisted assessment as an empty assessment" do
    run = create(:agent_run, :completed, project:, issue:)
    run.update!(reconciliation: { "assessment" => nil })

    expect(described_class.persisted_for([ issue ])).to eq(issue.id => {})
  end

  # @spec OPERATOR-INBOX-016
  it "reads assessment data without loading agent run transcripts or requerying supplied evidence" do
    pull_request
    run = create(:agent_run, :completed, project: project, issue: issue)
    run.update!(reconciliation: { "assessment" => described_class.snapshot(run, { "classification" => "unknown" }) })
    evidence = Issues::CloseoutEvidence.call(issue)
    queries = []
    subscriber = ->(*args) { queries << ActiveSupport::Notifications::Event.new(*args).payload[:sql] }

    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      expect(described_class.call(issue, evidence: evidence).stale?).to be(false)
    end

    expect(queries.grep(/SELECT "agent_runs"\.\*/)).to be_empty
    expect(queries.grep(/SELECT .*FROM "issues"/)).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-023
  it "keeps a closed child unmet and marks the audit stale instead of inventing acceptance" do
    pull_request
    owner = create(:issue, project:, github_state: "closed", github_number: 902)
    run = create(:agent_run, :completed, project:, issue:, pull_request_number: pull_request.github_number)
    run.update!(reconciliation: {
      "assessment" => {
        "source_revision" => "old evidence", "intent_revision" => "old intent", "assessed_at" => 3.days.ago.iso8601,
        "criteria" => [ { "criterion" => "Measure latency", "state" => "unmet", "owner_issue_number" => owner.github_number } ],
        "classification" => "missing_measured_results"
      }
    })

    result = described_class.call(issue)

    expect(result.stale?).to be(true)
    expect(result.criteria.first.fetch("state")).to eq("unmet")
    expect(result.criteria.first.dig("owner", "open")).to be(false)
    expect(result.next_action.fetch("kind")).to eq("fresh_audit")
  end

  # @spec PARTIAL-CLOSEOUT-023
  it "uses persisted human prerequisites and an open owner without a render-time assessment" do
    pull_request
    owner = create(:issue, project:, github_state: "open", github_number: 903)
    run = create(:agent_run, :completed, project:, issue:, pull_request_number: pull_request.github_number)
    assessment = {
      "criteria" => [
        { "criterion" => "Measure latency", "state" => "unknown", "owner_issue_number" => owner.github_number,
          "prerequisite_kind" => "human", "prerequisite" => "Operator attaches production p95." }
      ],
      "classification" => "blocked_implementation", "next_action" => { "kind" => "wait_for_owner", "explanation" => "Owner is collecting evidence." }
    }
    run.update!(reconciliation: { "assessment" => described_class.snapshot(run, assessment) })

    result = described_class.call(issue)

    expect(result.stale?).to be(false)
    expect(result.criteria.first).to include("state" => "unknown", "prerequisite_kind" => "human")
    expect(result.criteria.first.dig("owner", "number")).to eq(owner.github_number)
    expect(result.next_action.fetch("kind")).to eq("wait_for_owner")
  end

  # @spec PARTIAL-CLOSEOUT-032
  it "marks an assessment stale when its source run records validation evidence" do
    pull_request
    run = create(:agent_run, :completed, project:, issue:, pull_request_number: pull_request.github_number)
    run.update!(reconciliation: { "assessment" => described_class.snapshot(run, { "classification" => "unknown" }) })

    run.update!(reconciliation: run.reconciliation.merge(
      "technical_prerequisite_evidence" => { "validation_run_id" => 42, "status" => "completed" }
    ))

    expect(described_class.call(issue)).to be_stale
  end

  # @spec TRUSTED-MEASUREMENTS-006
  it "marks an assessment stale when current trusted live measurement evidence arrives" do
    pull_request
    run = create(:agent_run, :completed, project:, issue:, pull_request_number: pull_request.github_number)
    run.update!(reconciliation: { "assessment" => described_class.snapshot(run, { "classification" => "unknown" }) })

    create(:trusted_measurement_attempt, :succeeded, project:, issue:, deployed_revision: "rev-1")

    expect(described_class.call(issue)).to be_stale
  end

  # @spec PARTIAL-CLOSEOUT-023 — defense-in-depth for already-persisted
  # assessments that pre-date the LLM-side schema validation, or that
  # escaped it on the legacy text path: a non-Hash `next_action` value
  # would otherwise NoMethodError on `String#to_h`, crashing every Inbox
  # render that hits the issue (#4208 review thread).
  it "treats a persisted non-Hash next_action as missing and infers a fallback" do
    pull_request
    run = create(:agent_run, :completed, project:, issue:, pull_request_number: pull_request.github_number)
    assessment = {
      "source_revision" => described_class.source_revision_for(issue),
      "intent_revision" => described_class.intent_revision_for(issue),
      "assessed_at" => Time.current.iso8601,
      "criteria" => [ { "criterion" => "Measure latency", "state" => "satisfied" } ],
      "next_action" => "request a bounded audit"
    }
    run.update!(reconciliation: { "assessment" => assessment })

    result = described_class.call(issue)

    expect(result.next_action.fetch("kind")).to eq("close_on_github")
    expect(result.next_action.fetch("explanation")).to be_present
  end

  # @spec PARTIAL-CLOSEOUT-047
  it "fails closed when persisted input coverage has an invalid shape" do
    pull_request
    run = create(:agent_run, :completed, project:, issue:)
    assessment = described_class.snapshot(run, {
      "gaps" => [], "criteria" => [ { "criterion" => "Measure latency", "state" => "satisfied" } ],
      "input_coverage" => "invalid"
    })
    run.update!(reconciliation: { "assessment" => assessment })

    result = described_class.call(issue)

    expect(result.closeout_state).to eq("unmet_criteria")
    expect(result.next_action.fetch("kind")).to eq("supply_evidence")
    expect(PartialCloseouts::SourceClosureDisposition.call(issue:, assessment:).fetch("disposition")).to eq("track")
  end

  # @spec PARTIAL-CLOSEOUT-069
  it "names Paid-owned PR-body recovery while retaining the assessor's substantive next action" do
    pull_request
    run = create(:agent_run, :completed, project:, issue:)
    assessment = described_class.snapshot(run, {
      "gaps" => [], "criteria" => [ { "criterion" => "Measure latency", "state" => "unmet" } ],
      "next_action" => { "kind" => "continue_implementation", "explanation" => "Run the bounded latency check." },
      "input_coverage" => {
        "complete" => false, "reasons" => [ "merged_pr_body_truncated" ],
        "components" => [ { "kind" => "merged_pr_body", "status" => "truncated", "pr_number" => pull_request.github_number, "recovery_owner" => "paid" } ]
      }
    })
    run.update!(reconciliation: { "assessment" => assessment })

    result = described_class.call(issue)

    expect(result.closeout_state).to eq("unmet_criteria")
    expect(result.next_action).to include("kind" => "refresh_merged_pr_evidence", "recovery_owner" => "paid")
    expect(result.next_action.fetch("affected_components")).to include(hash_including("pr_number" => pull_request.github_number))
    expect(result.next_action.fetch("after_recovery")).to include("kind" => "continue_implementation")
  end

  %w[independent_acceptance_audit complete_bounded_semantic_acceptance_check_on_source_issue].each do |kind|
    # @spec PARTIAL-CLOSEOUT-069
    it "recovers legacy PR-body coverage while retaining #{kind}" do
      pull_request.update!(body: "a" * 6_001)
      run = create(:agent_run, :completed, project:, issue:)
      next_action = { "kind" => kind, "explanation" => "Complete the remaining substantive acceptance." }
      coverage = { "complete" => false, "reasons" => [ "merged_pr_body_truncated" ], "warnings" => [] }
      assessment = described_class.snapshot(run, {
        "gaps" => [], "criteria" => [ { "criterion" => "Measure latency", "state" => "unmet" } ],
        "next_action" => next_action, "input_coverage" => coverage
      })
      run.update!(reconciliation: { "assessment" => assessment })
      original = run.reload.reconciliation.deep_dup

      result = described_class.call(issue)

      expect(result.stale?).to be(false)
      expect(result.closeout_state).to eq("unmet_criteria")
      expect(result.next_action).to include("kind" => "refresh_merged_pr_evidence", "recovery_owner" => "paid")
      expect(result.next_action.fetch("affected_components")).to include(hash_including("pr_number" => pull_request.github_number))
      expect(result.next_action.fetch("after_recovery")).to eq(next_action)
      expect(result.assessment.fetch("input_coverage")).to eq(coverage)
      expect(run.reload.reconciliation).to eq(original)
    end
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "fails closed for a legacy assessment without an inventory" do
    pull_request
    run = create(:agent_run, :completed, project:, issue:)
    run.update!(reconciliation: { "assessment" => {
      "source_revision" => described_class.source_revision_for(issue),
      "intent_revision" => described_class.intent_revision_for(issue),
      "assessed_at" => Time.current.iso8601,
      "gaps" => [], "criteria" => [ { "criterion" => "Measure latency", "state" => "satisfied" } ]
    } })

    result = described_class.call(issue)

    expect(result.closeout_state).to eq("unmet_criteria")
    expect(result.criteria.first).not_to have_key("criterion_id")
    expect(PartialCloseouts::SourceClosureDisposition.call(issue:, assessment: result.assessment).fetch("disposition")).to eq("track")
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "fails closed for an inventory that is not bound to the current intent revision" do
    pull_request
    run = create(:agent_run, :completed, project:, issue:)
    assessment = described_class.snapshot(run, {
      "criterion_inventory" => [ { "id" => "latency", "criterion" => "Measure latency" } ],
      "gaps" => [], "criteria" => [ { "criterion" => "Measure latency", "state" => "satisfied" } ]
    })
    run.update!(reconciliation: { "assessment" => assessment })

    result = described_class.call(issue)

    expect(result.closeout_state).to eq("unmet_criteria")
    expect(PartialCloseouts::SourceClosureDisposition.call(issue:, assessment: result.assessment).fetch("disposition")).to eq("track")
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "records the scope recorded for the current intent revision" do
    intent_revision = described_class.intent_revision_for(issue)
    run = create(:agent_run, :completed, project:, issue:)
    run.update!(reconciliation: { "assessment" => {
      "intent_revision" => intent_revision,
      "criterion_inventory" => [ { "id" => described_class.inventory_id(issue:, intent_revision:,
        criterion: "Measure latency"), "criterion" => "Measure latency" } ]
    } })

    scope = described_class.recorded_scope_for(issue)

    expect(scope.criteria).to eq([ "Measure latency" ])
    expect(scope.size).to eq(1)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "does not bind a recorded inventory extracted for another source revision" do
    other_revision = Digest::SHA256.hexdigest("another approved intent")
    run = create(:agent_run, :completed, project:, issue:)
    run.update!(reconciliation: { "assessment" => {
      "intent_revision" => described_class.intent_revision_for(issue),
      "criterion_inventory" => [ { "id" => described_class.inventory_id(issue:, intent_revision: other_revision,
        criterion: "Measure latency"), "criterion" => "Measure latency" } ]
    } })

    scope = described_class.recorded_scope_for(issue)

    expect(scope.criteria).to be_empty
    expect(scope.size).to eq(1)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "records no scope for a changed source intent revision" do
    run = create(:agent_run, :completed, project:, issue:)
    run.update!(reconciliation: { "assessment" => {
      "intent_revision" => Digest::SHA256.hexdigest("another approved intent"),
      "criterion_inventory" => [ { "id" => "latency", "criterion" => "Measure latency" } ]
    } })

    scope = described_class.recorded_scope_for(issue)

    expect(scope.criteria).to be_empty
    expect(scope.size).to eq(0)
  end

  # @spec PARTIAL-CLOSEOUT-023 — defense-in-depth: a `criteria` array that
  # contains a non-Hash entry would otherwise NoMethodError on
  # `String#merge`, crashing the Inbox pane and authorized chat context.
  it "skips non-Hash criteria entries instead of crashing the render" do
    pull_request
    run = create(:agent_run, :completed, project:, issue:, pull_request_number: pull_request.github_number)
    assessment = {
      "source_revision" => Issues::CloseoutEvidence.call(issue).digest,
      "intent_revision" => described_class.intent_revision_for(issue),
      "assessed_at" => Time.current.iso8601,
      "criteria" => [ { "criterion" => "Measure latency", "state" => "satisfied" }, "wire dispatch" ]
    }
    run.update!(reconciliation: { "assessment" => assessment })

    expect { described_class.call(issue) }.not_to raise_error
    result = described_class.call(issue)
    expect(result.criteria.size).to eq(1)
    expect(result.criteria.first["criterion"]).to eq("Measure latency")
  end

  # @spec PARTIAL-CLOSEOUT-023 — pre-PR gaps-only assessments never had
  # `source_revision` / `intent_revision` recorded, so every legacy row is
  # stale on the digest mismatch alone — but nothing actually changed in
  # evidence or intent. The view must distinguish this from a genuine
  # revision change so operators get an actionable message instead of
  # contradictory copy ("no criterion-level assessment recorded" + "is
  # stale because evidence changed") right after deploy (#4208 review).
  it "is stale with no revision metadata recorded (legacy gaps-only assessment)" do
    pull_request
    run = create(:agent_run, :completed, project:, issue:, pull_request_number: pull_request.github_number)
    run.update!(reconciliation: {
      "assessment" => { "gaps" => [ { "criterion" => "Legacy gap", "kind" => "agent", "title" => "Ship it" } ] }
    })

    result = described_class.call(issue)

    expect(result.stale?).to be(true)
    expect(result.source_revision).to be_nil
    expect(result.intent_revision).to be_nil
  end
end
