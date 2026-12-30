# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseoutProjectionReconciliationSweepJob do # @spec PARTIAL-CLOSEOUT-042
  include ActiveJob::TestHelper

  context "when automatic source-closure recovery is stopped" do
    let(:project) { create(:project, auto_pick_enabled: true, source_closure_automatic_max_attempts: 3) }
    let(:issue) { create(:issue, project:) }
    let(:run) { create(:agent_run, project:, issue:, status: "waiting_recovery", result_commit_sha: "a" * 40) }

    def stop_recovery(reason: "automatic_recovery_budget_exhausted", category: "timeout", **state)
      run.update_columns(reconciliation: { "source_closure_recovery" => {
        "stop_reason" => reason, "failure_category" => category, "recovery_attempt" => 3
      }.merge(state.stringify_keys) })
    end

    it "ignores another delivery's stale marker and preserves a live claim" do # @spec AGENT-RETRY-020
      marker = 2.hours.ago.iso8601
      stop_recovery(next_retry_at: marker, claimed_at: Time.current.iso8601)
      job = SourceClosureRecoveryJob.new(run.id, expected_retry_at: 3.hours.ago.iso8601)
      GoodJob::Job.insert!({ job_class: job.class.name, active_job_id: job.job_id, serialized_params: job.serialize })
      described_class.perform_now
      expect(run.reload.reconciliation.dig("source_closure_recovery", "next_retry_at")).to eq(marker)
      stop_recovery(next_retry_at: marker, claimed_at: 1.hour.ago.iso8601)
      described_class.perform_now
      expect(run.reload.reconciliation.dig("source_closure_recovery", "next_retry_at")).to be_nil
    end

    it "reconciles an overdue orphan without spending an attempt or accepting a late delivery" do # @spec AGENT-RETRY-020
      marker = 2.hours.ago.iso8601
      stop_recovery(category: "branch_mismatch", next_retry_at: marker)
      expect { 2.times { described_class.perform_now } }.not_to have_enqueued_job(SourceClosureRecoveryJob)
      expect(run.reload.reconciliation.fetch("source_closure_recovery")).to include(
        "next_retry_at" => nil, "recovery_attempt" => 3, "failure_category" => "branch_mismatch")
      expect(Notification.active.where(subject: run, source: PartialCloseouts::SourceClosureRecoveryInbox::SOURCE).count).to eq(1)
      SourceClosureRecoveryJob.perform_now(run.id, expected_retry_at: marker)
      expect(run.reload.reconciliation.dig("source_closure_recovery", "recovery_attempt")).to eq(3)
    end

    it "replaces a missing delivery once when automatic recovery is still authorized" do # @spec AGENT-RETRY-020
      marker = 2.hours.ago.iso8601
      stop_recovery(reason: nil, recovery_attempt: 1, next_retry_at: marker)
      expect { 2.times { described_class.perform_now } }.to have_enqueued_job(SourceClosureRecoveryJob).once
      state = run.reload.reconciliation.fetch("source_closure_recovery")
      expect(state.fetch("next_retry_at")).to be_present
      expect(state.fetch("next_retry_at")).not_to eq(marker)
      expect(state.fetch("recovery_attempt")).to eq(1)
    end

    it "preserves an overdue marker while a recovery job still owns it" do # @spec AGENT-RETRY-020
      marker = 2.hours.ago.iso8601
      stop_recovery(next_retry_at: marker)
      job = SourceClosureRecoveryJob.new(run.id, expected_retry_at: marker)
      GoodJob::Job.insert!({ job_class: job.class.name, active_job_id: job.job_id, serialized_params: job.serialize })
      described_class.perform_now
      expect(run.reload.reconciliation.dig("source_closure_recovery", "next_retry_at")).to eq(marker)
    end

    it "does not probe a fresh claim with a negative UTC offset" do # @spec PARTIAL-CLOSEOUT-061
      stop_recovery(reason: nil, recovery_attempt: 1, claimed_at: Time.current.in_time_zone("America/Los_Angeles").iso8601)
      expect(SourceClosureRecoveryJob).not_to receive(:workflow_status)
      described_class.perform_now
    end

    it "advances past live claims to a timed-out workflow in the next batch" do # @spec PARTIAL-CLOSEOUT-061
      allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
      live = create_list(:agent_run, described_class::AUTO_RESUMPTION_LIMIT, project:, status: "waiting_recovery",
        reconciliation: { "source_closure_recovery" => { "recovery_attempt" => 1, "claimed_at" => 1.hour.ago.iso8601 } })
      stop_recovery(reason: nil, recovery_attempt: 2, claimed_at: 1.hour.ago.iso8601)
      statuses = Temporalio::Client::WorkflowExecutionStatus
      allow(SourceClosureRecoveryJob).to receive(:workflow_status).and_return(statuses::RUNNING)
      allow(SourceClosureRecoveryJob).to receive(:workflow_status).with(run.id, 2).and_return(statuses::TIMED_OUT)

      expect { 2.times { described_class.perform_now } }.to have_enqueued_job(SourceClosureRecoveryJob).once
      expect(live.first.reload.reconciliation.dig("source_closure_recovery", "claimed_at")).to be_present
      expect(run.reload.reconciliation.dig("source_closure_recovery", "claimed_at")).to be_nil
    end

    it "resumes a timed-out claim once without resetting its consumed attempts" do # @spec PARTIAL-CLOSEOUT-061
      stop_recovery(reason: nil, recovery_attempt: 2, claimed_at: 1.hour.ago.iso8601)
      allow(SourceClosureRecoveryJob).to receive(:workflow_status).with(run.id, 2)
        .and_return(Temporalio::Client::WorkflowExecutionStatus::TIMED_OUT)
      expect { 2.times { described_class.perform_now } }.to have_enqueued_job(SourceClosureRecoveryJob).once
      expect(run.reload.reconciliation.fetch("source_closure_recovery")).to include(
        "claimed_at" => nil, "recovery_attempt" => 2, "next_retry_at" => be_present)
    end

    it "preserves a newer claim that replaced the timed-out attempt during the status check" do # @spec PARTIAL-CLOSEOUT-061
      stop_recovery(reason: nil, recovery_attempt: 1, claimed_at: 1.hour.ago.iso8601)
      allow(SourceClosureRecoveryJob).to receive(:workflow_status) do
        stop_recovery(reason: nil, recovery_attempt: 2, claimed_at: Time.current.iso8601)
        Temporalio::Client::WorkflowExecutionStatus::TIMED_OUT
      end
      expect { described_class.perform_now }.not_to have_enqueued_job(SourceClosureRecoveryJob)
      expect(run.reload.reconciliation.fetch("source_closure_recovery")).to include(
        "claimed_at" => be_present, "recovery_attempt" => 2)
    end

    it "keeps an expired claim when Temporal status is unavailable" do # @spec PARTIAL-CLOSEOUT-061
      marker = 1.hour.ago.iso8601
      stop_recovery(reason: nil, recovery_attempt: 1, claimed_at: marker)
      error = Temporalio::Error::RPCError.new("unavailable", code: Temporalio::Error::RPCError::Code::UNAVAILABLE,
        raw_grpc_status: nil)
      allow(SourceClosureRecoveryJob).to receive(:workflow_status).and_raise(error)
      expect { described_class.perform_now }.not_to have_enqueued_job(SourceClosureRecoveryJob)
      expect(run.reload.reconciliation.dig("source_closure_recovery", "claimed_at")).to eq(marker)
    end

    it "retains the exhausted budget after a confirmed timeout" do # @spec PARTIAL-CLOSEOUT-061
      stop_recovery(reason: nil, recovery_attempt: 3, claimed_at: 1.hour.ago.iso8601)
      allow(SourceClosureRecoveryJob).to receive(:workflow_status)
        .and_return(Temporalio::Client::WorkflowExecutionStatus::TIMED_OUT)
      expect { described_class.perform_now }.not_to have_enqueued_job(SourceClosureRecoveryJob)
      expect(run.reload.reconciliation.fetch("source_closure_recovery")).to include(
        "claimed_at" => nil, "recovery_attempt" => 3, "stop_reason" => "automatic_recovery_budget_exhausted")
    end

    # @spec PARTIAL-CLOSEOUT-061
    it "schedules one recovery after a raised limit without spending a claim" do
      stop_recovery
      notification = PartialCloseouts::SourceClosureRecoveryInbox.reconcile!(agent_run: run)

      expect { described_class.perform_now }.not_to have_enqueued_job(SourceClosureRecoveryJob)
      project.update!(source_closure_automatic_max_attempts: 20)

      expect { 2.times { described_class.perform_now } }
        .to have_enqueued_job(SourceClosureRecoveryJob).with(run.id, expected_retry_at: kind_of(String)).once
      retry_marker = enqueued_jobs.find { |job| job[:job] == SourceClosureRecoveryJob }.fetch(:args).second.fetch("expected_retry_at")
      expect(run.reload.reconciliation.fetch("source_closure_recovery")).to include(
        "recovery_attempt" => 3, "next_retry_at" => be_present)
      expect(retry_marker).to eq(run.reconciliation.dig("source_closure_recovery", "next_retry_at"))
      expect(notification.reload.resolved_at).to be_present
    end

    # @spec PARTIAL-CLOSEOUT-061
    it "waits for automatic admission to reopen" do
      stop_recovery(reason: "automatic_recovery_authorization_withdrawn")
      project.update!(auto_pick_enabled: false, source_closure_automatic_max_attempts: 20)
      expect { described_class.perform_now }.not_to have_enqueued_job(SourceClosureRecoveryJob)
      project.update!(auto_pick_enabled: true)
      expect { described_class.perform_now }
        .to have_enqueued_job(SourceClosureRecoveryJob).with(run.id, expected_retry_at: kind_of(String))
    end

    # @spec PARTIAL-CLOSEOUT-061
    it "preserves branch mismatch stops even if the allowance increases" do
      stop_recovery(category: "branch_mismatch")
      project.update!(source_closure_automatic_max_attempts: 20)
      expect { described_class.perform_now }.not_to have_enqueued_job(SourceClosureRecoveryJob)
    end
  end

  it "enqueues recomputation when admission inputs changed without a callback" do
    project = create(:project)
    issue = create(:issue, project:)
    FeatureFlags.enable!(:partial_closeout_lane_read_model, project:)
    Issues::StalledCloseoutProjection.call(project:)
    clear_enqueued_jobs

    issue.update_columns(updated_at: 1.minute.from_now)

    expect { described_class.perform_now }
      .to have_enqueued_job(RecomputePartialCloseoutProjectionJob).with(project.id)
  end

  # @spec OPERATOR-INBOX-031
  it "surfaces an unchanged source-closure blocker created before callbacks existed" do
    project = create(:project)
    run = create(:agent_run, project:, status: "waiting_recovery")
    run.update_columns(reconciliation: { "source_closure_recovery" => { "failure_category" => "timeout" } })

    expect { described_class.perform_now }
      .to change { Notification.where(source: PartialCloseouts::SourceClosureRecoveryInbox::SOURCE, subject: run).count }
      .from(0).to(1)
  end

  it "reopens a resolved notification while the unchanged source-closure blocker remains" do
    project = create(:project)
    run = create(:agent_run, project:, status: "waiting_recovery")
    run.update_columns(reconciliation: { "source_closure_recovery" => { "failure_category" => "timeout" } })
    notification = PartialCloseouts::SourceClosureRecoveryInbox.reconcile!(agent_run: run)
    notification.update!(resolved_at: Time.current)

    expect { described_class.perform_now }
      .to change { notification.reload.resolved_at }.to(nil)
  end

  it "does not surface waiting recovery runs without source-closure metadata" do
    run = create(:agent_run, status: "waiting_recovery")

    expect { described_class.perform_now }
      .not_to change { Notification.where(source: PartialCloseouts::SourceClosureRecoveryInbox::SOURCE, subject: run).count }
  end

  it "does not surface claimed or scheduled branch mismatches" do
    claimed = create(:agent_run, status: "waiting_recovery")
    scheduled = create(:agent_run, status: "waiting_recovery")
    claimed.update_columns(reconciliation: { "source_closure_recovery" => {
      "failure_category" => "branch_mismatch", "claimed_at" => Time.current.iso8601
    } })
    scheduled.update_columns(reconciliation: { "source_closure_recovery" => {
      "failure_category" => "branch_mismatch", "next_retry_at" => 10.minutes.from_now.iso8601
    } })

    expect { described_class.perform_now }
      .not_to change { Notification.where(source: PartialCloseouts::SourceClosureRecoveryInbox::SOURCE).count }
  end

  # @spec PARTIAL-CLOSEOUT-045 OPERATOR-INBOX-031
  it "surfaces a source-closure blocker after its claim lease expires" do
    run = create(:agent_run, status: "waiting_recovery")
    run.update_columns(reconciliation: { "source_closure_recovery" => {
      "failure_category" => "timeout",
      "claimed_at" => (PartialCloseouts::SourceClosureRecovery::RETRY_DELAY + 1.second).ago.iso8601
    } })

    expect { described_class.perform_now }
      .to change { Notification.where(source: PartialCloseouts::SourceClosureRecoveryInbox::SOURCE, subject: run).count }
      .from(0).to(1)
  end

  it "bounds legacy blocker reconciliation across the whole sweep" do
    stub_const("#{described_class}::RECOVERY_INBOX_BATCH_LIMIT", 1)
    2.times do
      run = create(:agent_run, status: "waiting_recovery")
      run.update_columns(reconciliation: { "source_closure_recovery" => { "failure_category" => "timeout" } })
    end

    expect { described_class.perform_now }
      .to change { Notification.where(source: PartialCloseouts::SourceClosureRecoveryInbox::SOURCE).count }.by(1)
  end

  it "preloads tenant feature settings for the sweep" do
    create_list(:project, 2)

    queries = capture_queries { described_class.perform_now }
    tenant_setting_queries = queries.grep(/FROM "tenant_settings"/)

    expect(tenant_setting_queries.size).to eq(1)
  end

  it "enqueues recomputation when a lost delete callback leaves the latest timestamp unchanged" do
    project = create(:project)
    older_issue = create(:issue, project:, updated_at: 2.minutes.ago)
    create(:issue, project:, updated_at: 1.minute.ago)
    FeatureFlags.enable!(:partial_closeout_lane_read_model, project:)
    Issues::StalledCloseoutProjection.call(project:)

    older_issue.destroy!
    clear_enqueued_jobs

    expect { described_class.perform_now }
      .to have_enqueued_job(RecomputePartialCloseoutProjectionJob).with(project.id)
  end

  it "enqueues recomputation when a design-amendment hold callback is missed" do
    project = create(:project)
    feature_intent = create(:feature_intent, project:)
    amendment = create(:design_amendment, feature_intent:, project:)
    issue = create(:issue, project:)
    FeatureFlags.enable!(:partial_closeout_lane_read_model, project:)
    Issues::StalledCloseoutProjection.call(project:)

    create(:design_amendment_pause, design_amendment: amendment, issue:)
    clear_enqueued_jobs

    expect { described_class.perform_now }
      .to have_enqueued_job(RecomputePartialCloseoutProjectionJob).with(project.id)
  end

  it "enqueues recomputation when a design-amendment release callback is missed" do
    project = create(:project)
    feature_intent = create(:feature_intent, project:)
    amendment = create(:design_amendment, feature_intent:, project:)
    issue = create(:issue, project:)
    pause = create(:design_amendment_pause, design_amendment: amendment, issue:)
    FeatureFlags.enable!(:partial_closeout_lane_read_model, project:)
    Issues::StalledCloseoutProjection.call(project:)

    pause.update_columns(status: "released", released_at: Time.current, updated_at: Time.current)
    clear_enqueued_jobs

    expect { described_class.perform_now }
      .to have_enqueued_job(RecomputePartialCloseoutProjectionJob).with(project.id)
  end

  it "enqueues recomputation for an enabled project without a successful checkpoint" do
    project = create(:project)
    FeatureFlags.enable!(:partial_closeout_lane_read_model, project:)
    clear_enqueued_jobs

    expect { described_class.perform_now }
      .to have_enqueued_job(RecomputePartialCloseoutProjectionJob).with(project.id)
  end

  it "does not enqueue recomputation for a current checkpoint" do
    project = create(:project)
    FeatureFlags.enable!(:partial_closeout_lane_read_model, project:)
    Issues::StalledCloseoutProjection.call(project:)
    clear_enqueued_jobs

    expect { described_class.perform_now }
      .not_to have_enqueued_job(RecomputePartialCloseoutProjectionJob)
  end

  it "enqueues recomputation when an analysis backoff expires without a row change" do
    project = create(:project)
    issue = create(:issue, project:, issue_analysis_next_attempt_at: 5.minutes.from_now,
      issue_analysis_backoff_set_at: Time.current)
    FeatureFlags.enable!(:partial_closeout_lane_read_model, project:)
    Issues::StalledCloseoutProjection.call(project:)
    original_updated_at = issue.reload.updated_at
    clear_enqueued_jobs

    travel 6.minutes do
      expect { described_class.perform_now }
        .to have_enqueued_job(RecomputePartialCloseoutProjectionJob).with(project.id)
    end

    expect(issue.reload.updated_at).to eq(original_updated_at)
  end

  it "enqueues recomputation when the unsynced-PR grace period expires without a row change" do
    project = create(:project)
    issue = create(:issue, project:)
    run = create(:agent_run, project:, issue:, goal: "create_pr", status: "completed",
      pull_request_number: 999, completed_at: 30.minutes.ago)
    FeatureFlags.enable!(:partial_closeout_lane_read_model, project:)
    Issues::StalledCloseoutProjection.call(project:)
    original_updated_at = run.reload.updated_at
    clear_enqueued_jobs

    travel 31.minutes do
      expect { described_class.perform_now }
        .to have_enqueued_job(RecomputePartialCloseoutProjectionJob).with(project.id)
    end

    expect(run.reload.updated_at).to eq(original_updated_at)
  end
end
