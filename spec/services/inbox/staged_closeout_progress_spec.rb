# frozen_string_literal: true

require "rails_helper"

# @spec STAGED-CLOSEOUT-ADOPTION-014
RSpec.describe Inbox::StagedCloseoutProgress do
  let(:project) { create(:project) }
  let(:owner) { create(:user, :owner, account: project.account) }
  let(:issue) { create(:issue, project:) }
  let(:criterion) { "Planning-hold observation" }
  let(:retry_policy) { {} }

  around do |example|
    prior = ENV["PAID_DEPLOYED_REVISION"]
    ENV["PAID_DEPLOYED_REVISION"] = "fixture-live-progress-target"
    example.run
  ensure
    ENV["PAID_DEPLOYED_REVISION"] = prior
  end

  before do
    project.update!(created_by: owner)
    FeatureFlags.enable!(:automation_phases, project:)
    Automation::PhaseSettings::Update.call(project:, user: owner, params: { "phases" => { "operations" => true } })
    StagedCloseoutAdoption::Enroll.call(project:, actor: owner, enabled: true)
    create(:agent_run, :completed, project:, issue:, goal: "analyze_issue", result_commit_sha: nil,
      reconciliation: { "assessment" => {
        "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
        "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
        "criteria" => [ { "criterion" => criterion, "state" => "unmet" } ], "gaps" => []
      } })
    StagedCloseoutAdoption::Mappings.approve(project:, actor: owner, issue:, attributes: {
      criterion_key: criterion, stage: "live_environment", phase: "operations", target_shape: "live_signal",
      execution_path: "trusted_measurement", target_key: "agent_planning_hold_reconciliation_closed_count",
      environment_class: Rails.env.to_s, freshness_seconds: 60, retry_policy: })
  end

  def verification
    described_class.call(issue:).find { |milestone| milestone.id == "closeout_verification" }
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "loads reviewed policy amendments once for all closure requirements" do
    second_criterion = "Second live observation"
    assessment_run = AgentRun.find_by!(issue:, goal: "analyze_issue")
    assessment = assessment_run.reconciliation.fetch("assessment")
    assessment_run.update!(reconciliation: { "assessment" => assessment.merge(
      "criteria" => assessment.fetch("criteria") + [ { "criterion" => second_criterion, "state" => "unmet" } ]
    ) })
    StagedCloseoutAdoption::Mappings.approve(project:, actor: owner, issue:, attributes: {
      criterion_key: second_criterion, stage: "live_environment", phase: "operations", target_shape: "live_signal",
      execution_path: "trusted_measurement", target_key: "agent_planning_hold_reconciliation_closed_count",
      environment_class: Rails.env.to_s, freshness_seconds: 60, retry_policy: {}
    })
    amendment_queries = []
    subscriber = lambda do |event|
      next if event.payload[:name] == "SCHEMA"

      amendment_queries << event.payload[:sql] if event.payload[:sql].include?("staged_closeout_policy_amendments")
    end

    readiness = CloseoutVerifications::ClosureReadiness.new(issue:, criteria: [ criterion, second_criterion ])
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { readiness.requirements }

    expect(amendment_queries.size).to eq(1)
  end

  it "shows queued identity and a waiting action without enqueuing work on read" do
    run = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
    expect { verification }.not_to change(AgentRun, :count)
    expect(verification.state).to eq("waiting")
    expect(verification.evidence.sole).to include(criterion:, run_state: "queued",
      revision: "fixture-live-progress-target", environment: "test")
    expect(verification.evidence.sole).not_to have_key(:capacity_reason)
    expect(verification.next_action).to include("Wait")
    expect(run.reload.status).to eq("queued")
    expect { verification }.not_to change(Notification, :count)
    expect(Inbox::Queue.call(user: owner, kind: Inbox::Queue::ACTION_REQUIRED_KIND)).to be_empty
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-019
  it "shows a queued capacity deferral without asking for human intervention" do
    run = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
    run.update!(external_metadata: run.external_metadata.merge("closeout_capacity" => { "reason" => "project_hard_ceiling" }))

    expect(verification.state).to eq("waiting")
    expect(verification.evidence.sole).to include(capacity_reason: "project_hard_ceiling")
    expect(verification.next_action).to include("capacity", "scheduled sweep")
    expect(Inbox::Queue.call(user: owner, kind: Inbox::Queue::ACTION_REQUIRED_KIND)).to be_empty
  end

  it "distinguishes a running check from completed acceptance" do
    run = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
    run.update!(status: "running", started_at: Time.current)
    milestones = described_class.call(issue:)
    expect(verification.state).to eq("current")
    expect(milestones.find { |entry| entry.id == "acceptance_audit" }.state).not_to eq("complete")
    expect(milestones.find { |entry| entry.id == "source_closure" }.state).not_to eq("complete")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-016
  it "names the source unpause action instead of waiting for a deferred check to finish" do
    run = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
    stub_request(:post, "https://api.github.com/repos/#{project.full_name}/issues/#{issue.github_number}/labels")
      .to_return(status: 200, body: "[]")
    issue.update!(paused: true)

    expect(verification.state).to eq("blocked")
    expect(verification.next_action).to include("Unpause the source issue")
    expect(run.reload.status).to eq("queued")
  end

  it "shows actual observed values and expiry separately from an unmet audit" do
    run = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
    CloseoutVerificationJob.perform_now(run.id)
    expect(verification.state).to eq("complete")
    expect(verification.evidence.sole).to include(outcome: "observed", environment: "test")
    expect(verification.evidence.sole.fetch(:expires_at)).to be_present
    expect(described_class.call(issue:).find { |entry| entry.id == "acceptance_audit" }.state).not_to eq("complete")
    travel 61.seconds do
      expect(verification.state).to eq("stale")
      expect(verification.next_action).to include("attempt allowance is exhausted")
      expect(verification.evidence.sole).to include(attempt: 1, maximum_attempts: 1, retry_reason: "retry_exhausted")
    end
  end

  context "with separate renewal and failure allowances" do
    let(:retry_policy) do
      { "max_attempts" => 1, "max_renewals" => 1, "renewal_backoff_seconds" => 60,
        "retryable_outcomes" => [] }
    end

    # @spec STAGED-CLOSEOUT-ADOPTION-020
    it "shows exhausted renewal guidance from the complete mapping history" do
      first = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
      CloseoutVerificationJob.perform_now(first.id)

      travel 61.seconds
      second = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
      CloseoutVerificationJob.perform_now(second.id)
      travel 61.seconds

      expect(verification.next_action).to include("renewal allowance is exhausted")
      expect(verification.evidence.sole).to include(retry_reason: "renewal_exhausted")
    ensure
      travel_back
    end

    # @spec STAGED-CLOSEOUT-ADOPTION-014 STAGED-CLOSEOUT-ADOPTION-020
    it "reuses the progress evidence projection when evaluating an expired result" do
      run = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
      CloseoutVerificationJob.perform_now(run.id)
      evidence_queries = []
      subscriber = lambda do |event|
        sql = event.payload[:sql]
        evidence_queries << sql if sql.include?('"closeout_verification_generation"') && sql.include?('"verification_result"')
      end

      travel 61.seconds do
        ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { verification }
      end

      expect(evidence_queries.size).to eq(1)
    end
  end

  it "does not mistake an old queued target for the latest completed verification" do
    old = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
    ENV["PAID_DEPLOYED_REVISION"] = "fixture-new-live-progress-target"
    current = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
    CloseoutVerificationJob.perform_now(current.id)

    expect(old.reload.status).to eq("queued")
    expect(verification.state).to eq("complete")
    expect(verification.evidence.sole).to include(run_state: "completed", revision: "fixture-new-live-progress-target")
    shared = Inbox::ProgressProjection.call(issue:).to_h
    expect(shared.fetch(:milestones).find { |entry| entry[:id] == "closeout_verification" }.fetch(:evidence))
      .to eq(verification.evidence)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-014 STAGED-CLOSEOUT-ADOPTION-020
  it "selects the newest admission identity when generations restart" do
    old = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
    old.update!(status: "failed", completed_at: 2.minutes.ago, closeout_verification_generation: 2,
      verification_result: { "closeout_verification" => { "outcome" => "failed" } })
    ENV["PAID_DEPLOYED_REVISION"] = "fixture-new-live-progress-target"
    current = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole

    expect(current.closeout_verification_generation).to eq(0)
    expect(verification.state).to eq("waiting")
    expect(verification.evidence.sole).to include(
      run_id: current.id, run_state: "queued", revision: "fixture-new-live-progress-target", attempt: 1
    )
  end

  it "shows a current failed read as blocked even when older targets are stale" do
    first = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
    CloseoutVerificationJob.perform_now(first.id)
    ENV["PAID_DEPLOYED_REVISION"] = "fixture-failed-live-progress-target"
    current = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
    # Inject below the registry so the reviewed check digest stays unchanged.
    fired = false
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
      next if fired || !event.payload[:sql].match?(/SELECT COUNT.*"notifications"/m)

      fired = true
      raise ActiveRecord::StatementInvalid, "fixture progress read failed"
    end
    expect { CloseoutVerificationJob.perform_now(current.id) }.to raise_error(StandardError, /fixture progress read failed/)

    expect(verification.state).to eq("blocked")
    expect(verification.evidence.sole.fetch(:outcome)).to eq("failed")
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  # @spec HOSTED-CI-EVIDENCE-008 HOSTED-CI-EVIDENCE-010
  it "shows hosted outcomes, counts and provider identity through the shared progress projection" do
    prepare_hosted_source
    target = { key: ".github/workflows/ci.yml", version: "paid_rspec_full_v1:123:#{'c' * 40}", digest: "d" * 64 }
    allow(CloseoutVerifications::HostedCiContract).to receive(:resolve).and_return(target)
    mapping = StagedCloseoutAdoption::Mappings.approve(project:, actor: owner, issue:, attributes: {
      criterion_key: criterion, stage: "merged_revision", phase: "release_deployment", target_shape: "source_pr_merged_revision",
      execution_path: "hosted_ci", target_key: target.fetch(:key), freshness_seconds: 60 })
    run = create(:agent_run, project:, issue:, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, agent_type: "internal_agent",
      synthetic: true, status: "completed", completed_at: Time.current, source_pull_request_number: 42,
      base_commit_sha: "a" * 40, closeout_mapping_id: mapping.id, closeout_criterion_key: criterion,
      closeout_recipe_version: mapping.target_version, closeout_recipe_digest: mapping.target_digest)
    record = hosted_progress_record(run, mapping)
    allow(CloseoutVerifications::Evidence).to receive(:records_for)
      .with(issue, runs: array_including(run)).and_return([ record ])

    entry = verification.evidence.sole

    expect(entry.fetch(:observed_values)).to include("provider_outcome" => "success", "coverage_outcome" => "complete",
      "run_id" => 51, "attempt" => 2, "source_head_sha" => "b" * 40, "tested_candidate_sha" => "e" * 40,
      "example_count" => 14, "passed_example_count" => 12, "pending_count" => 2)
    expect(entry.fetch(:observed_at)).to eq(record.fetch("hosted_observed_at"))
  end

  # @spec HOSTED-CI-EVIDENCE-010
  it "shows why a hosted observation is unavailable instead of only its outcome" do
    prepare_hosted_source
    target = { key: ".github/workflows/ci.yml", version: "paid_rspec_full_v1:123:#{'c' * 40}", digest: "d" * 64 }
    allow(CloseoutVerifications::HostedCiContract).to receive(:resolve).and_return(target)
    mapping = StagedCloseoutAdoption::Mappings.approve(project:, actor: owner, issue:, attributes: {
      criterion_key: criterion, stage: "merged_revision", phase: "release_deployment", target_shape: "source_pr_merged_revision",
      execution_path: "hosted_ci", target_key: target.fetch(:key), freshness_seconds: 60 })
    run = create(:agent_run, project:, issue:, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, agent_type: "internal_agent",
      synthetic: true, status: "failed", completed_at: Time.current, source_pull_request_number: 42,
      base_commit_sha: "a" * 40, closeout_mapping_id: mapping.id, closeout_criterion_key: criterion,
      closeout_recipe_version: mapping.target_version, closeout_recipe_digest: mapping.target_digest)
    record = hosted_progress_record(run, mapping).merge(
      "outcome" => "unavailable", "hosted_ci" => hosted_progress_record(run, mapping).fetch("hosted_ci")
        .merge("provider_outcome" => "unknown", "coverage_outcome" => "unverified", "collection_reason" => "artifact_redirect_not_approved")
        .except("summary"))
    allow(CloseoutVerifications::Evidence).to receive(:records_for)
      .with(issue, runs: array_including(run)).and_return([ record ])

    expect(verification.evidence.sole.fetch(:observed_values)).to include("collection_reason" => "artifact_redirect_not_approved")
  end

  def hosted_progress_record(run, mapping)
    { "verification_run_id" => run.id, "mapping_id" => mapping.id, "kind" => "hosted_ci", "current" => true,
      "outcome" => "passed", "hosted_observed_at" => Time.current.utc.iso8601(6),
      "hosted_ci" => { "provider_outcome" => "success", "coverage_outcome" => "complete",
        "workflow" => { "run_id" => 51, "attempt" => 2, "expected_head_sha" => "b" * 40 }, "summary" => {
          "context" => { "candidate_sha" => "e" * 40 }, "example_count" => 14,
          "passed_example_count" => 12, "failed_example_count" => 0, "pending_count" => 2,
          "full_rspec_execution_complete" => true } } }
  end

  def prepare_hosted_source
    create(:issue, :pull_request, project:, parent_issue: issue, github_state: "closed", pr_review_phase: "merged",
      merged_commit_sha: "a" * 40, last_scanned_head_sha: "b" * 40)
    run = issue.agent_runs.completed.order(:id).last
    assessment = run.reconciliation.fetch("assessment")
    assessment["source_revision"] = PartialCloseouts::Assessment.source_revision_for(issue)
    run.update!(reconciliation: { "assessment" => assessment })
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "reports failed-check attempts separately from successful renewal generations" do
    StagedCloseoutAdoption::Mappings.approve(project:, actor: owner, issue:, attributes: {
      criterion_key: criterion, stage: "live_environment", phase: "operations", target_shape: "live_signal",
      execution_path: "trusted_measurement", target_key: "agent_planning_hold_reconciliation_closed_count",
      environment_class: Rails.env.to_s, freshness_seconds: 60,
      retry_policy: { "max_attempts" => 1, "max_renewals" => 2, "renewal_backoff_seconds" => 60 }
    })

    3.times do
      run = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
      CloseoutVerificationJob.perform_now(run.id)
      travel 61.seconds
    end

    expect(verification.evidence.sole).to include(attempt: 0, maximum_attempts: 1)
    expect(verification.evidence.sole).to include(retry_reason: "renewal_exhausted")
  ensure
    travel_back
  end

  it "reports an exhausted multi-run renewal allowance" do
    StagedCloseoutAdoption::Mappings.approve(project:, actor: owner, issue:, attributes: {
      criterion_key: criterion, stage: "live_environment", phase: "operations", target_shape: "live_signal",
      execution_path: "trusted_measurement", target_key: "agent_planning_hold_reconciliation_closed_count",
      environment_class: Rails.env.to_s, freshness_seconds: 60,
      retry_policy: { "max_attempts" => 2, "max_renewals" => 1, "renewal_backoff_seconds" => 60 }
    })
    first = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
    CloseoutVerificationJob.perform_now(first.id)
    travel 61.seconds
    second = CloseoutVerifications::AdmitLiveTarget.call(project:).runs.sole
    CloseoutVerificationJob.perform_now(second.id)
    travel 61.seconds
    expect(verification.next_action).to include("renewal allowance is exhausted")
    expect(verification.evidence.sole).to include(retry_reason: "renewal_exhausted")
  ensure
    travel_back
  end
end
