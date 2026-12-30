# frozen_string_literal: true

require "rails_helper"

# @spec STAGED-CLOSEOUT-ADOPTION-015
RSpec.describe CloseoutVerifications::RetryPolicy do
  let(:project) { create(:project, auto_pick_enabled: true) }
  let(:owner) { create(:user, :owner, account: project.account) }
  let(:issue) { create(:issue, project:) }
  let(:reviewed_retry_policy) { { "max_attempts" => 3 } }
  let(:criterion) { "Retryable live observation" }
  let(:assessment_run) do
    create(:agent_run, :completed, project:, issue:, goal: "analyze_issue", result_commit_sha: nil,
      reconciliation: { "assessment" => {
        "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
        "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
        "criteria" => [ { "criterion" => criterion, "state" => "unmet" } ], "gaps" => []
      } })
  end

  around do |example|
    previous = ENV["PAID_DEPLOYED_REVISION"]
    ENV["PAID_DEPLOYED_REVISION"] = "fixture-reviewed-retry-target"
    example.run
  ensure
    ENV["PAID_DEPLOYED_REVISION"] = previous
  end

  before do
    project.update!(created_by: owner)
    FeatureFlags.enable!(:automation_phases, project:)
    Automation::PhaseSettings::Update.call(project:, user: owner, params: { "phases" => { "operations" => true } })
    StagedCloseoutAdoption::Enroll.call(project:, actor: owner, enabled: true)
    assessment_run
    StagedCloseoutAdoption::Mappings.approve(project:, actor: owner, issue:, attributes: {
      criterion_key: criterion, stage: "live_environment", phase: "operations", target_shape: "live_signal",
      execution_path: "trusted_measurement", target_key: "agent_planning_hold_reconciliation_closed_count",
      environment_class: Rails.env.to_s, freshness_seconds: 60, retry_policy: reviewed_retry_policy })
  end

  def admit
    CloseoutVerifications::AdmitLiveTarget.call(project:).runs
  end

  def approve_live_mapping(criterion_key)
    assessment = assessment_run.reconciliation.fetch("assessment")
    assessment["criteria"] << { "criterion" => criterion_key, "state" => "unmet" }
    assessment_run.update!(reconciliation: { "assessment" => assessment })
    StagedCloseoutAdoption::Mappings.approve(project:, actor: owner, issue:, attributes: {
      criterion_key:, stage: "live_environment", phase: "operations", target_shape: "live_signal",
      execution_path: "trusted_measurement", target_key: "agent_planning_hold_reconciliation_closed_count",
      environment_class: Rails.env.to_s, freshness_seconds: 60, retry_policy: reviewed_retry_policy
    })
  end

  def stub_pause_label_writes
    url = "https://api.github.com/repos/#{project.full_name}/issues/#{issue.github_number}/labels"
    stub_request(:post, url).to_return(status: 200, body: "[]")
    stub_request(:delete, "#{url}/paid-paused").to_return(status: 204)
  end

  def with_delivery_ownership(delivery, ownership)
    if ownership == "advisory"
      delivery.advisory_lock do
        expect(delivery).to be_advisory_locked
        yield
      end
    else
      delivery.update!(locked_by_process: GoodJob::Process.create!(state: {}))
      yield
    end
  end

  context "with a one-attempt policy" do
    let(:reviewed_retry_policy) { {} }

    # @spec STAGED-CLOSEOUT-ADOPTION-019
    it "reobserves the same queued generation even when only one attempt is permitted" do
      run = admit.sole
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear

      expect { CloseoutVerificationRetrySweepJob.perform_now }
        .to have_enqueued_job(CloseoutVerificationJob).with(run.id)
      expect(run.reload.status).to eq("queued")
      expect(AgentRun.where(issue:, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL).pluck(:id)).to eq([ run.id ])
    end
  end

  it "admits no verification after the source issue is closed" do
    issue.update!(github_state: "closed")
    expect(admit).to be_empty
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-016
  it "admits no verification while the source issue is paused" do
    stub_pause_label_writes
    issue.update!(paused: true)
    expect(admit).to be_empty
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-016
  it "defers a source-paused claim and resumes the same attempt after unpausing" do
    stub_pause_label_writes
    run = admit.sole
    issue.update!(paused: true)
    expect { CloseoutVerificationJob.perform_now(run.id) }.not_to change(TrustedMeasurementAttempt, :count)
    expect(run.reload.status).to eq("queued")
    issue.update!(paused: false)
    CloseoutVerificationJob.perform_now(run.id)
    expect(run.reload.status).to eq("completed")
    expect(AgentRun.where(issue:, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL).count).to eq(1)
  end

  it "does not read for a source closed after admission" do
    run = admit.sole
    issue.update!(github_state: "closed")
    expect { CloseoutVerificationJob.perform_now(run.id) }.not_to change(TrustedMeasurementAttempt, :count)
  end

  it "collects a new expired generation without modifying the old terminal receipt" do
    first = admit.sole
    CloseoutVerificationJob.perform_now(first.id)
    receipt = first.reload.verification_result.deep_dup
    completed = first.completed_at
    expect(admit).to be_empty
    travel 61.seconds do
      second = admit.sole
      expect(second.id).not_to eq(first.id)
      CloseoutVerificationJob.perform_now(second.id)
      expect(admit).to be_empty
    end
    expect(first.reload.verification_result).to eq(receipt)
    expect(first.completed_at).to eq(completed)
  end

  it "stops at the reviewed total attempt limit" do
    3.times do
      run = admit.sole
      CloseoutVerificationJob.perform_now(run.id)
      travel 61.seconds
    end
    expect(admit).to be_empty
    expect(AgentRun.where(issue:, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL).count).to eq(3)
  ensure
    travel_back
  end

  it "does not renew a cancelled identity" do
    run = admit.sole
    run.update!(status: "cancelled", completed_at: Time.current)
    travel 2.minutes do
      expect(admit).to be_empty
    end
  end

  it "enforces generation uniqueness in the database" do
    first = admit.sole
    CloseoutVerificationJob.perform_now(first.id)
    travel 61.seconds do
      second = admit.sole
      expect do
        AgentRun.transaction(requires_new: true) { second.dup.save! }
      end.to raise_error(ActiveRecord::RecordNotUnique, /live_closeout_verification_attempt_identity/)
      expect(admit).to be_empty
    end
  end

  it "does not recover retries after enrollment is disabled" do
    first = admit.sole
    CloseoutVerificationJob.perform_now(first.id)
    StagedCloseoutAdoption::Enroll.call(project:, actor: owner, enabled: false)
    travel 61.seconds do
      expect { CloseoutVerificationRetrySweepJob.perform_now }.not_to change(AgentRun, :count)
      expect(admit).to be_empty
    end
  end

  it "keeps the default retry policy at one total attempt" do
    expect(described_class.limit({})).to eq(1)
  end

  it "recovers an expired retry through the bounded sweep and deduplicates replay" do
    first = admit.sole
    CloseoutVerificationJob.perform_now(first.id)
    travel 61.seconds do
      CloseoutVerificationRetrySweepJob.perform_now
      CloseoutVerificationRetrySweepJob.perform_now
      runs = AgentRun.where(issue:, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL)
      expect(runs.count).to eq(2)
      expect(runs.order(:id).last.closeout_verification_generation).to eq(1)
    end
  end

  context "with the reviewed default policy" do
    let(:reviewed_retry_policy) { described_class.default_policy }

    # @spec STAGED-CLOSEOUT-ADOPTION-021
    it "recovers a reviewed timeout through the bounded sweep" do
      first = admit.sole
      first.update!(status: "timeout", completed_at: 61.seconds.ago,
        verification_result: { "closeout_verification" => {
          "technical_evidence" => { "cleanup" => { "completed" => true } }
        } })

      expect { CloseoutVerificationRetrySweepJob.perform_now }.to change(AgentRun, :count).by(1)
      expect(AgentRun.where(issue:, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL).order(:id).last)
        .to have_attributes(closeout_verification_generation: 1, status: "queued")
    end
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-015
  it "bounds queued delivery to one unfinished job per observed mapping across repeated sweeps" do
    previous_adapter = CloseoutVerificationJob.queue_adapter
    mappings = 7.times.map { |index| approve_live_mapping("Additional live observation #{index}") }
    runs = mappings.map do |mapping|
      CloseoutVerifications::AdmitLiveTarget.call(project:, mapping_ids: [ mapping.id ]).runs.sole
    end
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    CloseoutVerificationJob.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)

    expect { CloseoutVerificationRetrySweepJob.perform_now }
      .to change { GoodJob::Job.unfinished.where(job_class: CloseoutVerificationJob.name).count }.by(runs.size)
    expect { CloseoutVerificationRetrySweepJob.perform_now }
      .not_to change { GoodJob::Job.unfinished.where(job_class: CloseoutVerificationJob.name).count }
    expect(runs.map(&:reload).map(&:status)).to all(eq("queued"))

    GoodJob::Job.unfinished.where(job_class: CloseoutVerificationJob.name).first.update!(finished_at: Time.current)
    expect { CloseoutVerificationRetrySweepJob.perform_now }
      .to change { GoodJob::Job.unfinished.where(job_class: CloseoutVerificationJob.name).count }.by(1)
  ensure
    CloseoutVerificationJob.queue_adapter = previous_adapter
    GoodJob::Job.where(job_class: CloseoutVerificationJob.name).delete_all
  end

  %w[advisory claimed].each do |ownership|
    it "retains one unfinished delivery while #{ownership} ownership is active" do
      previous_adapter = CloseoutVerificationJob.queue_adapter
      run = admit.sole
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
      CloseoutVerificationJob.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
      job = CloseoutVerificationJob.perform_later(run.id)
      delivery = GoodJob::Job.find_by!(active_job_id: job.job_id)
      delivery.update!(performed_at: Time.current)

      with_delivery_ownership(delivery, ownership) do
        expect { CloseoutVerificationRetrySweepJob.perform_now }
          .not_to change { GoodJob::Job.unfinished.where(job_class: CloseoutVerificationJob.name).count }
      end

      delivery.update!(finished_at: Time.current, locked_by_id: nil)
      expect { CloseoutVerificationRetrySweepJob.perform_now }
        .to change { GoodJob::Job.unfinished.where(job_class: CloseoutVerificationJob.name).count }.by(1)
      expect(AgentRun.where(issue:, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL).pluck(:id)).to eq([ run.id ])
      expect(run.reload.status).to eq("queued")
    ensure
      CloseoutVerificationJob.queue_adapter = previous_adapter
      GoodJob::Job.where(job_class: CloseoutVerificationJob.name).delete_all
    end
  end

  it "refuses an unbounded reviewed allowance" do
    mapping = project.staged_closeout_mappings.approved.sole
    attributes = mapping.attributes.slice("criterion_key", "stage", "phase", "target_shape", "execution_path",
      "target_key", "environment_class", "freshness_seconds").merge("retry_policy" => { "max_attempts" => 100 })
    expect { StagedCloseoutAdoption::Mappings.approve(project:, actor: owner, issue:, attributes:) }
      .to raise_error(StagedCloseoutAdoption::Error, /one and three/)
  end

  it "admits the report-only audit for current staged evidence despite the ordinary PR-sync grace" do
    source_pr = create(:issue, :pull_request, project:, parent_issue: issue, github_number: 42,
      github_state: "closed", pr_review_phase: "merged", merged_commit_sha: "a" * 40)
    create(:agent_run, :completed, project:, issue:, goal: "create_pr", completed_at: Time.current,
      pull_request_number: 42, pull_request_url: source_pr.github_html_url, result_commit_sha: "a" * 40)
    run = admit.sole
    CloseoutVerificationJob.perform_now(run.id)

    requests = IssueContinuationRequest.where(issue:).where("evidence->>'continuation_mode' = 'acceptance_audit'")
    expect(requests.count).to eq(1)
    expect(Automation::Strategies::AutoPick::DefaultCandidateSource.eligible_scope(project)).not_to exist(id: issue.id)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  context "with separately reviewed live renewal allowance" do
    let(:reviewed_retry_policy) do
      { "max_attempts" => 1, "max_renewals" => 1, "renewal_backoff_seconds" => 60 }
    end

    it "refuses renewal after the retained measurement result changes" do
      first = admit.sole
      CloseoutVerificationJob.perform_now(first.id)
      result = first.reload.verification_result.deep_dup
      result.fetch("closeout_verification")["measurement_result"] = { "changed" => true }
      first.update!(verification_result: result)

      travel 61.seconds do
        expect(admit).to be_empty
      end
    end

    it "renews an expired collected observation once without replacing its history" do
      first = admit.sole
      CloseoutVerificationJob.perform_now(first.id)
      original = first.reload.verification_result.deep_dup
      original_completion = first.completed_at

      travel 61.seconds do
        renewed = admit
        expect(renewed.size).to eq(1)
        second = renewed.sole
        expect(second.closeout_verification_generation).to eq(1)
        expect(admit).to be_empty
        CloseoutVerificationJob.perform_now(second.id)
      end
      travel 122.seconds do
        expect(admit).to be_empty
      end

      expect(first.reload.verification_result).to eq(original)
      expect(first.completed_at).to eq(original_completion)
      expect(AgentRun.where(issue:, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL).count).to eq(2)
    end

    it "rechecks live renewal enrollment changed by a separate request without rewriting the old observation" do
      first = admit.sole
      CloseoutVerificationJob.perform_now(first.id)
      history = first.reload.attributes
      StagedCloseoutAdoption::Enroll.call(project: Project.find(project.id), actor: owner, enabled: false)

      travel 61.seconds do
        expect { expect(admit).to be_empty }.not_to change(AgentRun, :count)
        expect(first.reload.attributes).to eq(history)

        StagedCloseoutAdoption::Enroll.call(project: Project.find(project.id), actor: owner, enabled: true)
        expect(admit).to contain_exactly(have_attributes(closeout_verification_generation: 1))
      end
      expect(first.reload.attributes).to eq(history)
    end
  end
end
