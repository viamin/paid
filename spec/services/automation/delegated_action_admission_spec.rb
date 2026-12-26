# frozen_string_literal: true

require "rails_helper"

# @spec BOUNDED-PHASE-AUTHORIZATION-001 @spec BOUNDED-PHASE-AUTHORIZATION-002
RSpec.describe Automation::DelegatedActionAdmission do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:project) { create(:project, :with_github_installation, account: account, created_by: user) }
  let(:issue) { create(:issue, project: project) }
  let(:pull_request) do
    create(:issue, :pull_request, project: project, github_number: 42, parent_issue_id: issue.id)
  end

  before do
    FeatureFlags.enable!(:automation_phases, project:)
    FeatureFlags.enable!(:project_delegation, project:)
    project.update!(automation_phase_settings: {
      "phases" => { "coding" => true, "merge" => true }
    })
    create(:project_delegation_posture, project:, level: "bounded_delivery", revision: 1, selected_by: user)

    # Delegated work requires a current recorded assessment so rechecks are
    # otherwise current.
    [ issue, pull_request ].each do |work_item|
      assessment_run = create(:agent_run, :completed, project: project, issue: work_item)
      assessment_run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(
        assessment_run, { "criteria" => [], "gaps" => [] }
      ) })
    end
    allow(Automation::AssessBoundedScope).to receive(:call).and_return(
      Automation::AssessBoundedScope::Result.new(status: "in_scope", explanation: "test correspondence", evidence_refs: [])
    )
  end

  def authorize(action:, work_item: issue, stop_before_phase: "merge")
    create(:bounded_delegated_action,
      project: work_item.project,
      issue: work_item,
      action: action,
      evidence: described_class.admission_evidence(
        work_item: work_item, action: action, acceptance_refs: [ "AC-1" ], stop_before_phase: stop_before_phase
      ))
  end

  def recheck(goal: nil, action: nil, boundary: :dequeue, work_item: issue, trigger: :automatic,
    pull_request_number: nil, action_evidence: default_action_evidence(action || described_class::GOAL_ACTIONS[goal.to_s]))
    described_class.call(
      project: project,
      issue: work_item,
      pull_request_number: pull_request_number,
      goal: goal,
      action: action,
      action_evidence: action_evidence,
      boundary: boundary,
      trigger: trigger
    )
  end

  def default_action_evidence(action)
    {
      "review" => {
        failure_classification: "review_requested", attempted_recovery: "review",
        current_checks: [ "assessment" ], budget_evidence: "current"
      },
      "repair" => {
        cycle_evidence: [ "failed_check" ], proposed_repair: "bounded repair",
        result: "pending", recurrence_count: 1
      },
      "merge" => {
        required_checks: [ "ci" ], review_merge_state: "mergeable",
        dependencies: [], open_followups: []
      }
    }.fetch(action, {})
  end

  it "permits delegated work whose authorization is current at every fact" do # @spec PROJECT-DELEGATION-004
    authorize(action: "review")

    expect(recheck(goal: "review")).to be_permitted
    expect(Notification.count).to eq(0)
  end

  it "blocks execution when the action-specific contract rejects its evidence" do # @spec PROJECT-DELEGATION-003
    authorize(action: "review")

    result = recheck(goal: "review", action_evidence: {})

    expect(result).to be_blocked
    expect(result.reasons).to include("missing_failure_classification")
    expect(AccountActivityEvent.where(action: "project_delegation.action_evaluated").last.metadata)
      .to include("action" => "technical_stop_recovery", "result" => "focused_decision_required")
  end

  it "fails closed and records a security pause while no canonical security assessment is available" do # @spec PROJECT-DELEGATION-007
    FeatureFlags.enable!(:project_delegation_expansion, project:)
    authorize(action: "review")

    result = recheck(goal: "review")

    expect(result).to be_blocked
    expect(result.reasons).to include(:security)
    expect(InboxHistoryEvent.where(source: "project_delegation_pilot").pluck(:result))
      .to include("security_breach")
  end

  it "loads the governing authorization under its lifecycle lock" do # @spec BOUNDED-PHASE-AUTHORIZATION-004
    authorize(action: "review")
    statements = []
    subscriber = lambda { |_name, _start, _finish, _id, payload| statements << payload[:sql] }

    result = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      recheck(goal: "review")
    end

    expect(result).to be_permitted
    expect(statements).to include(match(/bounded_delegated_actions.*FOR UPDATE/i))
  end

  it "builds the closeout assessment once per boundary recheck" do # @spec PROJECT-DELEGATION-004
    authorize(action: "review")
    statements = []
    subscriber = lambda { |_name, _start, _finish, _id, payload| statements << payload[:sql] }

    result = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      recheck(goal: "review")
    end

    assessment_queries = statements.grep(/SELECT "agent_runs"\."reconciliation" FROM "agent_runs"/)
    # Omission safety adds one compact identity projection, not another full
    # assessment payload or a transcript-bearing AgentRun load.
    scope_queries = statements.grep(/jsonb_path_query_array\(reconciliation/)
    expect(result).to be_permitted
    expect(assessment_queries.size).to eq(1)
    expect(scope_queries.size).to eq(1)
    expect(statements.grep(/SELECT "agent_runs"\.\*/)).to be_empty
  end

  it "returns nil for work with no bounded authorization" do # @spec PROJECT-DELEGATION-004
    expect(recheck(goal: "review")).to be_nil
  end

  it "fails closed for a legacy authorization without canonical admission evidence" do # @spec BOUNDED-PHASE-AUTHORIZATION-004
    create(:bounded_delegated_action, project:, issue:, action: "review")

    result = recheck(goal: "review")

    expect(result).to be_blocked
    expect(result.reasons).to include(
      :intent_revision,
      :acceptance_revision,
      :evidence_revision,
      :posture_signature,
      :phase,
      :bounded_stop
    )
  end

  it "returns nil for goals with no delegable bounded action" do
    authorize(action: "review")

    expect(recheck(goal: "create_pr")).to be_nil
  end

  it "permits a delegated manual request when its phase is disabled" do # @spec PROJECT-DELEGATION-004 AUTOMATION-PHASES-003
    FeatureFlags.enable!(:automation_phases, project: project)
    project.update!(automation_phase_settings: {
      "phases" => { "coding" => false },
      "release" => false,
      "deployment" => false
    })
    authorize(action: "review")

    expect(recheck(goal: "review", trigger: :manual)).to be_permitted
  end

  it "resolves the PR work item for PR-scoped delegated runs" do
    authorize(action: "review", work_item: pull_request)

    result = recheck(work_item: nil, goal: "review", pull_request_number: 42)

    expect(result).to be_permitted
  end

  it "blocks and routes a focused decision when the authorization was revoked" do # @spec PROJECT-DELEGATION-004 BOUNDED-PHASE-AUTHORIZATION-004
    authorization = authorize(action: "review")
    authorization.update!(status: "revoked")

    result = recheck(goal: "review")

    expect(result).to be_blocked
    expect(result.reasons).to include(:authorization_lifecycle)
    notification = Notification.find_by(source: Automation::DelegatedWorkBoundary::NOTIFICATION_SOURCE)
    expect(notification).to be_blocking
    expect(notification.metadata).to include("boundary" => "dequeue", "reasons" => array_including("authorization_lifecycle"))
  end

  it "lets a newer explicit authorization supersede a revoked one" do
    stale = authorize(action: "review")
    stale.update!(status: "revoked")
    authorize(action: "review")

    expect(recheck(goal: "review")).to be_permitted
  end

  it "blocks when the work item's intent changed since admission" do # @spec PROJECT-DELEGATION-004
    authorize(action: "review")
    issue.update!(title: "A materially different request")

    result = recheck(goal: "review")

    expect(result).to be_blocked
    expect(result.reasons).to include(:intent_revision)
  end

  it "blocks when a label-derived review hold is applied" do # @spec PROJECT-DELEGATION-004 LABEL-CONTROL-001
    project.update!(label_integration_mode: "read_only")
    authorize(action: "review", work_item: pull_request)
    pull_request.update!(
      hold_for_review: false,
      labels: pull_request.labels + [ Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL ]
    )

    result = recheck(goal: "review", work_item: pull_request)

    expect(result).to be_blocked
    expect(result.reasons).to include(:explicit_hold)
  end

  it "blocks when the project posture narrows after admission" do # @spec PROJECT-DELEGATION-006
    authorize(action: "review")
    project.delegation_posture.update!(
      level: "conservative",
      revision: 2,
      enabled_action_classes: [],
      policy_signature: ProjectDelegation::Posture.policy_signature(project)
    )

    result = recheck(goal: "review")

    expect(result).to be_blocked
    expect(result.reasons).to include(:posture_signature, :phase_policy)
  end

  it "blocks when a rollout guard rolls a bounded posture back" do # @spec PROJECT-DELEGATION-006
    authorize(action: "review")
    FeatureFlags.disable!(:project_delegation, project:)

    result = recheck(goal: "review")

    expect(result).to be_blocked
    expect(result.reasons).to include(:posture_signature, :phase_policy)
  end

  it "applies the shared effective policy to delegated repair boundaries" do # @spec PROJECT-DELEGATION-005
    FeatureFlags.enable!(:automation_phases, project: project)
    project.update!(automation_phase_settings: {
      "phases" => { "coding" => false },
      "release" => false,
      "deployment" => false
    })
    authorize(action: "repair")

    result = recheck(goal: "layered_verification_repair", boundary: :repair)

    expect(result).to be_blocked
    expect(result.reasons).to include(:phase_policy)
  end

  it "blocks when a hard-stop budget is exceeded" do # @spec PROJECT-DELEGATION-004
    authorize(action: "review")
    create(:cost_budget, project: project, budget_type: "monthly", limit_cents: 100,
      current_usage_cents: 500, enforcement_mode: "hard_stop")

    result = recheck(goal: "review")

    expect(result).to be_blocked
    expect(result.reasons).to include(:budget)
  end

  it "pauses and requires reassessment when repair correspondence is unknown" do # @spec BOUNDED-PHASE-AUTHORIZATION-005 BOUNDED-PHASE-AUTHORIZATION-006
    authorization = authorize(action: "repair")
    allow(Automation::AssessBoundedScope).to receive(:call).and_return(
      Automation::AssessBoundedScope::Result.new(status: "unknown", explanation: "ambiguous", evidence_refs: [])
    )

    result = recheck(goal: "layered_verification_repair", boundary: :repair)

    expect(result).to be_blocked
    expect(result.reasons).to include(:scope_correspondence)
    expect(authorization.reload).to be_reassessment_required
    expect(authorization.reassessment_reasons).to include("scope_correspondence")
  end

  it "assesses repair scope outside the lifecycle lock and rechecks the current authorization" do # @spec BOUNDED-PHASE-AUTHORIZATION-004 BOUNDED-PHASE-AUTHORIZATION-006
    authorization = authorize(action: "repair")
    response = instance_double(AgentHarness::Response, success?: true,
      output: '{"status":"in_scope","explanation":"repair matches","evidence_refs":[]}')
    transaction_depth = ActiveRecord::Base.connection.open_transactions
    assessment_transaction_depth = nil
    allow(Automation::AssessBoundedScope).to receive(:call).and_call_original
    allow(Llm::Request).to receive(:call) do
      assessment_transaction_depth = ActiveRecord::Base.connection.open_transactions
      authorization.update!(status: "revoked")
      response
    end

    result = recheck(goal: "layered_verification_repair", boundary: :repair)

    expect(assessment_transaction_depth).to eq(transaction_depth)
    expect(result).to be_blocked
    expect(result.reasons).to include(:authorization_lifecycle)
  end

  it "does not admit a repair under an authorization superseded during scope assessment" do # @spec BOUNDED-PHASE-AUTHORIZATION-004 BOUNDED-PHASE-AUTHORIZATION-006
    authorization = authorize(action: "repair")
    superseding_authorization = nil
    allow(Automation::AssessBoundedScope).to receive(:call) do
      superseding_authorization = authorize(action: "repair")
      Automation::AssessBoundedScope::Result.new(status: "in_scope", explanation: "repair matches", evidence_refs: [])
    end

    result = recheck(goal: "layered_verification_repair", boundary: :repair)

    expect(result).to be_blocked
    expect(result.reasons).to include(:authorization_changed)
    expect(authorization.reload).to be_active
    expect(superseding_authorization).to be_active
  end

  it "blocks when the repository-control channel is inactive" do # @spec PROJECT-DELEGATION-004
    authorize(action: "review")
    project.github_installation.update!(revoked_at: Time.current)

    result = recheck(goal: "review")

    expect(result).to be_blocked
    expect(result.reasons).to include(:repository_controls)
  end

  it "blocks when the repository-control channel is absent" do # @spec PROJECT-DELEGATION-004
    pat_project = create(:project, account: account, created_by: user)
    pat_issue = create(:issue, project: pat_project)
    authorize(action: "review", work_item: pat_issue)

    result = described_class.call(project: pat_project, issue: pat_issue, goal: "review", boundary: :dequeue)

    expect(result).to be_blocked
    expect(result.reasons).to include(:repository_controls)
  end

  it "blocks when no current assessment is recorded for the work item" do # @spec PROJECT-DELEGATION-004
    authorize(action: "review")
    issue.agent_runs.update_all(reconciliation: {})

    result = recheck(goal: "review")

    expect(result).to be_blocked
    expect(result.reasons).to include(:assessment_availability)
  end

  it "checks merge execution at the closeout boundary against the merge stop" do # @spec PROJECT-DELEGATION-004
    authorize(action: "merge", work_item: pull_request, stop_before_phase: "release_deployment")

    expect(recheck(action: "merge", boundary: :closeout, work_item: pull_request)).to be_permitted
  end

  describe "same-work lineage governance" do
    it "admits delegated work on the linked pull request through the root issue's authorization" do # @spec BOUNDED-PHASE-AUTHORIZATION-002
      authorize(action: "review", work_item: issue)

      expect(recheck(goal: "review", work_item: pull_request)).to be_permitted
    end

    it "rechecks the pinned root's intent for lineage-governed pull request work" do # @spec BOUNDED-PHASE-AUTHORIZATION-002 BOUNDED-PHASE-AUTHORIZATION-004
      authorize(action: "review", work_item: issue)
      issue.update!(title: "A materially different request")

      result = recheck(goal: "review", work_item: pull_request)

      expect(result).to be_blocked
      expect(result.reasons).to include(:intent_revision)
    end

    it "requires explicit authorization for another issue" do # @spec BOUNDED-PHASE-AUTHORIZATION-001 BOUNDED-PHASE-AUTHORIZATION-002
      authorize(action: "review", work_item: issue)
      other_issue = create(:issue, project: project)

      expect(recheck(goal: "review", work_item: other_issue)).to be_nil
    end

    it "requires explicit authorization for a decomposed child issue" do # @spec BOUNDED-PHASE-AUTHORIZATION-001 BOUNDED-PHASE-AUTHORIZATION-002
      authorize(action: "review", work_item: issue)
      child_issue = create(:issue, project: project, parent_issue_id: issue.id)

      expect(recheck(goal: "review", work_item: child_issue)).to be_nil
    end

    it "requires explicit authorization for an unrelated pull request" do # @spec BOUNDED-PHASE-AUTHORIZATION-002
      authorize(action: "review", work_item: issue)
      other_pr = create(:issue, :pull_request, project: project, github_number: 84)

      expect(recheck(goal: "review", work_item: other_pr)).to be_nil
    end

    it "requires explicit authorization for a pull request linked after admission" do # @spec BOUNDED-PHASE-AUTHORIZATION-001 BOUNDED-PHASE-AUTHORIZATION-002
      late_issue = create(:issue, project: project)
      authorize(action: "review", work_item: late_issue)
      late_pr = create(:issue, :pull_request, project: project, github_number: 85, parent_issue_id: late_issue.id)

      expect(recheck(goal: "review", work_item: late_pr)).to be_nil
    end

    it "keeps lineage governance inside one tenant" do # @spec BOUNDED-PHASE-AUTHORIZATION-002
      authorize(action: "review", work_item: issue)
      other_account = create(:account)
      other_user = create(:user, account: other_account)
      other_project = create(:project, :with_github_installation, account: other_account, created_by: other_user)
      other_issue = create(:issue, project: other_project)

      expect(described_class.call(project: other_project, issue: other_issue, goal: "review",
        boundary: :dequeue)).to be_nil
      expect(other_project.bounded_delegated_actions.count).to eq(0)
    end

    it "rechecks lineage-governed work at the create, dequeue, and follow-up boundaries" do # @spec BOUNDED-PHASE-AUTHORIZATION-002 BOUNDED-PHASE-AUTHORIZATION-004
      authorization = authorize(action: "repair", work_item: issue)

      %i[create dequeue follow_up].each do |boundary|
        expect(recheck(goal: "layered_verification_repair", boundary:, work_item: pull_request)).to be_permitted
      end

      authorization.update!(status: "revoked")
      %i[create dequeue follow_up].each do |boundary|
        expect(recheck(goal: "layered_verification_repair", boundary:, work_item: pull_request)).to be_blocked
      end
    end
  end
end
