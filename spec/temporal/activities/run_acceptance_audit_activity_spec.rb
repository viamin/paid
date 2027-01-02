# frozen_string_literal: true

require "rails_helper"

RSpec.describe Activities::RunAcceptanceAuditActivity do
  let(:account) { create(:account) }
  let(:user) { create(:user, account:) }
  let(:project) { create(:project, account:, created_by: user) }
  let(:issue) { create(:issue, project:) }
  let(:run) { create(:agent_run, :queued, project:, issue:, goal: "analyze_issue") }

  # @spec LLM-ROUTING-015
  it "budgets inventory and assessment without requiring a fallback" do
    allow(Llm::AnalyzePartialCloseout).to receive_messages(
      fallback_runner_identifiers_for: [], call: { "gaps" => [] })

    described_class.new.execute(agent_run_id: run.id)

    expect(Llm::AnalyzePartialCloseout).to have_received(:call).with(
      agent_run: run, fallback_runner_identifiers: [], timeout: 120)
  end

  # @spec LLM-ROUTING-015
  it "caps both stages and all fallback attempts below the activity deadline" do
    fallbacks = %w[runner:101 runner:102 runner:103 runner:104]
    allow(Llm::AnalyzePartialCloseout).to receive_messages(
      fallback_runner_identifiers_for: fallbacks, call: { "gaps" => [] })

    described_class.new.execute(agent_run_id: run.id)

    expect(Llm::AnalyzePartialCloseout).to have_received(:call).with(
      agent_run: run, fallback_runner_identifiers: fallbacks, timeout: 300)
  end

  # @spec PARTIAL-CLOSEOUT-027 PARTIAL-CLOSEOUT-035
  it "persists a refreshed report without changing issue state" do
    issue.update!(paid_state: "in_progress")
    allow(Llm::AnalyzePartialCloseout).to receive(:call).and_return({ "gaps" => [] })

    described_class.new.execute(agent_run_id: run.id)

    expect(run.reload.reconciliation.dig("assessment", "source_revision")).to be_present
    expect(run.reload.reconciliation).to include("status" => "reconciled")
    expect(run.reload.status).to eq("completed")
    expect(issue.reload.paid_state).to eq("in_progress")
    expect(AutoResolveCloseoutJob).not_to have_been_enqueued
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "reuses a validated inventory after a failed verdict without publishing an assessment" do
    criterion = "Preserve source acceptance provenance"
    issue.update!(body: criterion)
    inventory = inventory_for(criterion)
    allow(Llm::Request).to receive(:call).and_return(Struct.new(:output).new({ "criteria" => [ criterion ] }.to_json))
    allow(Llm::Request).to receive(:call).with(hash_including(prompt: a_string_starting_with("Compare approved")))
      .and_raise(AgentHarness::TimeoutError)

    expect { described_class.new.execute(agent_run_id: run.id) }.to raise_error(Llm::AnalyzePartialCloseout::AssessmentFailure)
    run.reload.update!(status: "failed", completed_at: Time.current)
    expect(run.reconciliation).not_to have_key("assessment")
    expect(PartialCloseouts::Assessment.recorded_scope_for(issue)).to eq([ criterion ])

    stub_closeout_responses(criterion:)
    repeat_run = create(:agent_run, :queued, project:, issue:, goal: "analyze_issue")
    described_class.new.execute(agent_run_id: repeat_run.id)

    expect(repeat_run.reload.reconciliation.dig("assessment", "criterion_inventory")).to eq(inventory)
    expect(Llm::Request).to have_received(:call).with(hash_including(
      prompt: a_string_starting_with("Inventory source criteria")
    )).once
    issue.update!(body: "Different approved intent")
    expect(PartialCloseouts::Assessment.current_inventory_for(issue)).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "preserves authoritative inventory through a second unchanged audit" do
    criterion = "Preserve source acceptance provenance"
    issue.update!(body: criterion)
    intent_revision = PartialCloseouts::Assessment.intent_revision_for(issue)
    inventory = inventory_for(criterion)
    stub_closeout_responses(criterion:)

    described_class.new.execute(agent_run_id: run.id)
    repeat_run = create(:agent_run, :queued, project:, issue:, goal: "analyze_issue")
    described_class.new.execute(agent_run_id: repeat_run.id)

    assessment = repeat_run.reload.reconciliation.fetch("assessment")
    expect(assessment).to include("criterion_inventory" => inventory,
      "criterion_inventory_source_revision" => intent_revision)
    expect(assessment.fetch("criteria").first).to include(
      "criterion" => criterion, "criterion_id" => inventory.first.fetch("id"))
    expect(PartialCloseouts::Assessment.inventory_complete?(assessment)).to be(true)
    expect(PartialCloseouts::Assessment.current_inventory_for(issue)).to eq(inventory)
    expect(Llm::Request).to have_received(:call).with(hash_including(
      prompt: a_string_starting_with("Inventory source criteria")
    )).once
  end

  # @spec PARTIAL-CLOSEOUT-050
  it "binds a report-only audit assessment to the source PR-producing run evidence" do
    source_run = create(:agent_run, :completed, project:, issue:, goal: "create_pr",
      pull_request_number: 42, result_commit_sha: "source-pr-head",
      verification_result: { "status" => "passed", "summary" => "source verification" })
    run.update!(verification_result: { "status" => "not_run", "summary" => "report-only audit" })
    allow(Llm::AnalyzePartialCloseout).to receive(:call).and_return(
      "criterion_inventory" => [ { "id" => "works", "criterion" => "works" } ],
      "criterion_inventory_source_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "gaps" => [], "criteria" => [ { "criterion" => "works", "state" => "satisfied", "evidence" => [ { "label" => "spec/example_spec.rb:42" } ] } ]
    )

    described_class.new.execute(agent_run_id: run.id)

    assessment = run.reload.reconciliation.fetch("assessment")
    disposition = PartialCloseouts::SourceClosureDisposition.for_pull_request(
      issue:, assessment:, head_sha: source_run.result_commit_sha,
      verification_revision: PartialCloseouts::Assessment.verification_revision_for(source_run)
    )
    expect(assessment).to include(
      "pr_head_sha" => "source-pr-head",
      "verification_revision" => PartialCloseouts::Assessment.verification_revision_for(source_run)
    )
    expect(disposition.fetch("disposition")).to eq("close")
  end

  # @spec PARTIAL-CLOSEOUT-050
  it "binds a report-only audit to the latest follow-up evidence for the source PR" do
    create(:agent_run, :completed, project:, issue:, goal: "create_pr",
      pull_request_number: 42, result_commit_sha: "original-pr-head",
      verification_result: { "status" => "passed", "summary" => "original verification" })
    followup_run = create(:agent_run, :completed, project:, issue:, goal: "create_pr",
      source_pull_request_number: 42, result_commit_sha: "follow-up-pr-head",
      verification_result: { "status" => "passed", "summary" => "follow-up verification" })
    allow(Llm::AnalyzePartialCloseout).to receive(:call).and_return(
      "criterion_inventory" => [ { "id" => "works", "criterion" => "works" } ],
      "criterion_inventory_source_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "gaps" => [], "criteria" => [ { "criterion" => "works", "state" => "satisfied",
        "evidence" => [ { "label" => "spec/example_spec.rb:42" } ] } ]
    )

    described_class.new.execute(agent_run_id: run.id)

    assessment = run.reload.reconciliation.fetch("assessment")
    expect(assessment).to include(
      "pr_head_sha" => "follow-up-pr-head",
      "verification_revision" => PartialCloseouts::Assessment.verification_revision_for(followup_run)
    )
  end

  # @spec PROJECT-DELEGATION-009
  it "queues a closeout check only for an audit that captured delegated authority" do
    request = create(:issue_continuation_request, issue:, project:, requested_by: user,
      evidence: { "closeout_policy_signature" => "captured" })
    run.update!(continuation_request: request)
    allow(Llm::AnalyzePartialCloseout).to receive(:call).with(
      agent_run: run, fallback_runner_identifiers: [], timeout: 120
    ).and_return({ "gaps" => [] })

    described_class.new.execute(agent_run_id: run.id)

    expect(AutoResolveCloseoutJob).to have_been_enqueued.with(run.id)
  end

  # @spec PARTIAL-CLOSEOUT-035
  it "records operator prerequisites before completing a report with gaps" do
    issue.update!(paid_state: "in_progress")
    allow(Llm::AnalyzePartialCloseout).to receive(:call).and_return(
      "gaps" => [ { "criterion" => "macOS acceptance", "kind" => "human",
        "next_step" => "Run the approved macOS pilot.",
        "attribution" => { "coverage" => "established", "source_issue_number" => issue.github_number,
          "owner_issue_number" => issue.github_number, "criterion" => "macOS acceptance" } } ]
    )

    described_class.new.execute(agent_run_id: run.id)

    expect(run.reload.reconciliation).to include("status" => "awaiting_operator")
    expect(Notification.where(subject: issue, blocking: true)).to exist
    expect(issue.reload.paid_state).to eq("in_progress")
  end

  # @spec PARTIAL-CLOSEOUT-049
  it "passes configured fallback runners to a bounded audit assessment" do
    primary = create(:runner, user: user, runner_key: "codex")
    fallback = create(:runner, user: user, runner_key: "gemini")
    run.update!(runner: primary)
    user.settings.update!(fallback_enabled: true, issue_analysis_fallback_runners: [ "gemini" ])
    allow(Llm::AnalyzePartialCloseout).to receive(:call).and_return({ "gaps" => [] })

    described_class.new.execute(agent_run_id: run.id)

    expect(Llm::AnalyzePartialCloseout).to have_received(:call).with(
      agent_run: run, fallback_runner_identifiers: array_including(fallback.routing_key), timeout: be_between(120, 300))
  end

  # @spec PARTIAL-CLOSEOUT-049
  it "does not pass fallback runners when fallback is disabled" do
    user.settings.update!(fallback_enabled: false, issue_analysis_fallback_runners: [ "gemini" ])
    allow(Llm::AnalyzePartialCloseout).to receive(:call).and_return({ "gaps" => [] })

    described_class.new.execute(agent_run_id: run.id)

    expect(Llm::AnalyzePartialCloseout).to have_received(:call).with(
      agent_run: run, fallback_runner_identifiers: [], timeout: 120)
  end

  # @spec PARTIAL-CLOSEOUT-045
  it "records a typed transient assessment failure for the retry sweep" do
    failure = Llm::AnalyzePartialCloseout::AssessmentFailure.new("Transport failed", category: "transport_error")
    allow(Llm::AnalyzePartialCloseout).to receive(:call).and_raise(failure)

    expect { described_class.new.execute(agent_run_id: run.id) }.to raise_error(failure)
    expect(run.reload.reconciliation.dig("acceptance_audit_failure", "category")).to eq("transport_error")
    expect(run.reconciliation).not_to have_key("assessment")
  end

  # @spec PARTIAL-CLOSEOUT-058
  it "persists bounded safe malformed-assessment diagnostics" do
    oversized_provider = "p" * 200
    failure = Llm::AnalyzePartialCloseout::AssessmentFailure.new("Invalid", category: "invalid_assessment",
      provider: oversized_provider, model: { unsafe: "value" }, request_id: "r" * 200, attempt_id: "a" * 200,
      invalid_fields: [ { path: "gaps[0].attribution", expected: "valid attribution", actual: "nil_class", ignored: "secret" } ])
    allow(Llm::AnalyzePartialCloseout).to receive(:call).and_raise(failure)

    expect { described_class.new.execute(agent_run_id: run.id) }.to raise_error(failure)
    expect(run.reload.reconciliation.fetch("acceptance_audit_failure")).to include(
      "category" => "invalid_assessment", "provider" => "p" * 120, "model" => "Hash",
      "request_id" => "r" * 120, "attempt_id" => "a" * 120,
      "invalid_fields" => [ { "path" => "gaps[0].attribution", "expected" => "valid attribution", "actual" => "nil_class" } ]
    )
  end

  # @spec PARTIAL-CLOSEOUT-058 PARTIAL-CLOSEOUT-059
  it "persists legacy configuration diagnostics without a route trace" do
    failure = Llm::AnalyzePartialCloseout::AssessmentFailure.new("Configuration failed", category: "configuration_error")
    allow(Llm::AnalyzePartialCloseout).to receive(:call).and_raise(failure)

    expect { described_class.new.execute(agent_run_id: run.id) }.to raise_error(failure)
    diagnostic = run.reload.reconciliation.fetch("acceptance_audit_failure")
    expect(diagnostic).to include("category" => "configuration_error")
    expect(diagnostic).not_to have_key("attempt_trace")
  end

  # @spec PROJECT-DELEGATION-002
  it "routes one focused re-decision when refreshed criteria drift from a settled checkpoint" do
    feature_intent = create(:feature_intent, project:)
    create(:feature_intent_issue, feature_intent:, issue:)
    checkpoint = settled_checkpoint_on!(feature_intent:, design_revision: "design-1", acceptance_revision: "criteria:stale")
    allow(Llm::AnalyzePartialCloseout).to receive(:call).and_return(
      "gaps" => [], "criteria" => [ { "criterion" => "works", "state" => "satisfied" } ]
    )

    expect {
      described_class.new.execute(agent_run_id: run.id)
    }.to change(Notification, :count).by(1)

    notification = Notification.find_by(source: "project_delegation.intent_checkpoint")
    expect(notification.metadata["authorization_id"]).to eq(checkpoint.id.to_s)
    expect(notification.metadata["reasons"]).to eq(
      "design_revision" => "design-1",
      "acceptance_revision" => Automation::DelegatedActionAdmission.revision_tokens(issue:)["acceptance_revision"]
    )
  end

  # @spec PROJECT-DELEGATION-002
  it "does not re-prompt a settled checkpoint whose acceptance binding still matches" do
    feature_intent = create(:feature_intent, project:)
    create(:feature_intent_issue, feature_intent:, issue:)
    allow(Llm::AnalyzePartialCloseout).to receive(:call).and_return(
      "gaps" => [], "criteria" => [ { "criterion" => "works", "state" => "satisfied" } ]
    )
    described_class.new.execute(agent_run_id: run.id)
    current_token = Automation::DelegatedActionAdmission.revision_tokens(issue:)["acceptance_revision"]
    settled_checkpoint_on!(feature_intent:, design_revision: "design-1", acceptance_revision: current_token)
    Notification.find_by(source: "project_delegation.intent_checkpoint")&.destroy
    repeat_run = create(:agent_run, :queued, project:, issue:, goal: "analyze_issue")

    expect {
      described_class.new.execute(agent_run_id: repeat_run.id)
    }.not_to change(Notification, :count)
  end

  private

  def inventory_for(criterion)
    intent_revision = PartialCloseouts::Assessment.intent_revision_for(issue)
    [ { "id" => PartialCloseouts::Assessment.inventory_id(issue:, intent_revision:, criterion:),
        "criterion" => criterion } ]
  end

  def stub_closeout_responses(criterion:)
    allow(Llm::Request).to receive(:call) do |prompt:, **|
      payload = if prompt.start_with?("Inventory source criteria")
        { "criteria" => [ criterion ] }
      else
        # The verdict answers the request-local reference the request advertised;
        # Paid resolves it back to the authoritative inventory identity.
        { "gaps" => [], "criteria" => [ { "criterion_ref" => "c1", "state" => "satisfied" } ] }
      end
      Struct.new(:output).new(payload.to_json)
    end
  end

  # Production shape: the checkpoint's questions come from a design run on
  # the audited issue, so the audit's re-recorded criteria are compared
  # against that checkpoint's acceptance binding.
  def settled_checkpoint_on!(feature_intent:, design_revision:, acceptance_revision:)
    binding_run = create(:agent_run, project:, issue:, goal: "create_feature")
    question = create(:feature_intent_decision, feature_intent:, source_agent_run: binding_run)
    checkpoint = ProjectDelegation::IntentCheckpoint::Plan.call(
      feature_intent:, questions: [ question ],
      recommendation: "Settle the material questions before approving the design.",
      alternatives: [], consequences: [ "Approval stays blocked until settled." ],
      affected_scope: {}, evidence: [],
      design_revision:, acceptance_revision:
    ).checkpoint
    ProjectDelegation::IntentCheckpoint::Settle.call(
      checkpoint:, actor: user, answers: { question.id.to_s => "Proceed." },
      design_revision:, acceptance_revision:
    )
    checkpoint
  end
end
