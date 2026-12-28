# frozen_string_literal: true

require "rails_helper"

# @spec AUTO-MERGE-015
RSpec.describe ConflictRepairs::AutomaticScopeRecovery do
  include ActiveJob::TestHelper

  let(:project) { create(:project, auto_scan_prs: true, auto_fix_merge_conflicts: true) }
  let(:requester) { create(:user, :member, account: project.account) }
  let(:issue) { create(:issue, :pull_request, project:, github_number: 42) }
  let!(:consumer) do
    GoodJob::Process.create!(state: {
      "hostname" => "scope-consumer", "pid" => Process.pid + 10_000,
      "schedulers" => [ { "queues" => "within_5_minutes", "max_threads" => 2 } ],
      "paid_scope_recovery_consumer" => ConflictRepairs::ScopeRecoveryConsumers::CAPABILITY.deep_dup
    })
  end
  let(:run) do
    create(:agent_run, :automatic, :failed, project:, issue:, initiating_user: requester, goal: "create_pr", focus: "merge_conflict",
      source_pull_request_number: 42, result_commit_sha: "result-sha",
      external_metadata: { "pre_run_head_sha" => "pre-sha", "conflict_repair_scope_assessment" => {
        "status" => "unavailable", "head_sha" => "result-sha", "integration_base_sha" => "base-sha" } })
  end

  before do
    allow(CostBudgets::Check).to receive(:call).and_return(allowed: true)
  end

  def schedule(base_sha: "base-sha")
    run
    described_class.call(project:, issue:, head_sha: "result-sha", base_sha:)
  end

  it "admits one durable job and charges one follow-up across repeated scans", :scope_consumer_readiness do
    expect { 2.times { schedule } }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).exactly(:once)
    expect(issue.reload.pr_followup_count).to eq(1)
    expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
      "head_sha" => "result-sha", "base_sha" => "base-sha", "status" => "queued")
    expect(run).to have_attributes(status: "failed", result_commit_sha: "result-sha")
  end

  context "with consumer readiness evidence", :scope_consumer_readiness do
    it "does not admit expanded retries to a single-attempt legacy consumer" do
      legacy = { "protocol" => 1, "timeout_artifacts" => true, "replacement_ranges" => true }
      consumer.update!(state: consumer.state.merge("paid_scope_recovery_consumer" => legacy))

      expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      expect(issue.reload.pr_followup_count).to eq(0)
    end

    %w[* +maintenance,within_5_minutes -maintenance].each do |queues|
      it "accepts compatible recovery consumers for #{queues}" do
        consumer.update!(state: consumer.state.merge("schedulers" => [ { "queues" => queues, "max_threads" => 1 } ]))

        expect { schedule }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once
        expect(issue.reload.pr_followup_count).to eq(1)
      end
    end

    it "does not admit work to a scheduler that excludes its queue" do
      consumer.update!(state: consumer.state.merge("schedulers" => [ { "queues" => "-within_5_minutes", "max_threads" => 1 } ]))

      expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      expect(issue.reload.pr_followup_count).to eq(0)
    end

    [ [ "capability is missing", nil ],
      [ "the protocol is older", { "protocol" => 0, "timeout_artifacts" => true, "replacement_ranges" => true } ],
      [ "the consumer lacks newer-base recovery", ConflictRepairs::ScopeRecoveryConsumers::CAPABILITY.merge("protocol" => 3) ],
      [ "timeout artifacts are unsupported", ConflictRepairs::ScopeRecoveryConsumers::CAPABILITY.merge("timeout_artifacts" => false) ],
      [ "replacement ranges are unsupported", ConflictRepairs::ScopeRecoveryConsumers::CAPABILITY.merge("replacement_ranges" => false) ],
      [ "bounded attempts are unsupported", ConflictRepairs::ScopeRecoveryConsumers::CAPABILITY.merge("bounded_attempts" => false) ]
    ].each do |reason, capability|
      it "does not reserve an allowance when #{reason}" do
        consumer.update!(state: consumer.state.merge("paid_scope_recovery_consumer" => capability))

        expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
        expect(issue.reload.pr_followup_count).to eq(0)
        expect(run.reload.external_metadata).not_to have_key("automatic_scope_recovery")
      end
    end

    it "does not reserve expanded work for a consumer without typed assessor failure support" do
      consumer.update!(state: consumer.state.merge("paid_scope_recovery_consumer" =>
        ConflictRepairs::ScopeRecoveryConsumers::CAPABILITY.except("typed_failures")))

      expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      expect(issue.reload.pr_followup_count).to eq(0)
    end

    it "does not reserve work without the shared-deadline capability" do
      consumer.update!(state: consumer.state.merge("paid_scope_recovery_consumer" =>
        ConflictRepairs::ScopeRecoveryConsumers::CAPABILITY.except("shared_deadline")))

      expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      expect(issue.reload.pr_followup_count).to eq(0)
    end

    it "does not advertise the new deadline while the inherited job wrapper is legacy" do
      stub_const("ReassessConflictRepairScopeJob::SCOPE_RECOVERY_PROTOCOL", 2)

      expect(ConflictRepairs::ScopeRecoveryConsumers.capability).to be_nil
    end

    it "does not reserve work without a live consumer" do
      consumer.destroy!

      expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      expect(issue.reload.pr_followup_count).to eq(0)
    end

    it "does not reserve work while a legacy consumer remains in the cohort" do
      GoodJob::Process.create!(state: consumer.state.except("paid_scope_recovery_consumer"))

      expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      expect(issue.reload.pr_followup_count).to eq(0)
    end

    it "does not reserve work from a stale capability heartbeat" do
      consumer.update!(updated_at: (GoodJob::Process::EXPIRED_INTERVAL + 1.minute).ago)

      expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      expect(issue.reload.pr_followup_count).to eq(0)
    end

    # @spec AUTO-MERGE-015
    it "reserves work while a busy consumer's heartbeat lags within GoodJob's expiry interval" do
      consumer.update!(updated_at: 2.minutes.ago)

      expect { schedule }.to have_enqueued_job(ReassessAutomaticConflictScopeJob)
    end

    it "requires a scheduler for the recovery queue" do
      consumer.update!(state: consumer.state.merge("schedulers" => [ { "queues" => "maintenance", "max_threads" => 1 } ]))

      expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      expect(issue.reload.pr_followup_count).to eq(0)
    end
  end

  context "when a pushed artifact times out during completion bookkeeping" do
    before do
      origin = 5.minutes.ago
      run.update!(status: "timeout", completed_at: origin + 120,
        external_metadata: run.external_metadata.merge("conflict_repair_scope_assessment" =>
          run.external_metadata.fetch("conflict_repair_scope_assessment").merge("base_sha" => "pre-sha")))
      AgentRunPhase.record!(agent_run: run, phase_key: "run_agent", phase_group: "agent",
        started_at: origin, finished_at: origin + 60)
      AgentRunPhase.record!(agent_run: run, phase_key: "push_branch", phase_group: "post",
        started_at: origin + 65, finished_at: origin + 70)
      AgentRunPhase.record!(agent_run: run, phase_key: "complete_existing_pr_run", phase_group: "post",
        started_at: origin + 75, finished_at: origin + 100, status: "failed",
        metadata: { "scope_assessment_status" => "unavailable" })
    end

    it "reserves only one existing allowance without restarting the timed-out producer" do
      expect { 2.times { schedule } }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).exactly(:once)

      expect(issue.reload.pr_followup_count).to eq(1)
      expect(run.reload).to have_attributes(status: "timeout", result_commit_sha: "result-sha")
    end

    it "does not automatically reassess a substantive timeout rejection" do
      run.external_metadata.fetch("conflict_repair_scope_assessment")["status"] = "rejected"
      run.save!
      run.agent_run_phases.find_by!(phase_key: "complete_existing_pr_run").update!(
        metadata: { "scope_assessment_status" => "rejected" })

      expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      expect(issue.reload.pr_followup_count).to eq(0)
      expect(run.reload.status).to eq("timeout")
    end
  end

  it "does not admit a substantive rejection" do
    run.external_metadata["conflict_repair_scope_assessment"]["status"] = "rejected"
    run.save!
    expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
  end

  # @spec AUTO-MERGE-015
  it "does not reassess a rejected repair when the base advances" do
    run.external_metadata["conflict_repair_scope_assessment"]["status"] = "rejected"
    run.save!
    expect {
      described_class.call(project:, issue:, head_sha: "result-sha", base_sha: "new-base")
    }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
  end

  # @spec AUTO-MERGE-015
  it "does not admit a repair with a contradictory pre-run SHA" do
    run.external_metadata["conflict_repair_scope_assessment"]["base_sha"] = "another-producer"
    run.save!
    expect { schedule(base_sha: "new-base") }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
    expect(issue.reload.pr_followup_count).to eq(0)
  end

  # @spec AUTO-MERGE-015
  it "recovers a failed ref read when the exact artifact and a fresh base are available" do
    run.external_metadata.fetch("conflict_repair_scope_assessment").merge!("base_sha" => "pre-sha", "integration_base_sha" => nil)
    run.save!
    expect { schedule(base_sha: "new-base") }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once
    expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include("base_sha" => "new-base")
  end

  it "does not admit a paused project" do
    project.update!(paused: true)
    expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
  end

  it "does not admit disabled automatic conflict repair" do
    project.update!(auto_fix_merge_conflicts: false)
    expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
  end

  it "respects the existing follow-up cap" do
    project.update!(max_pr_followup_runs: 1)
    issue.update!(pr_followup_count: 1)
    expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
  end

  it "respects an exhausted cost budget" do
    allow(CostBudgets::Check).to receive(:call).and_return(allowed: false)
    expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
  end

  it "does not renew admission after a terminal unavailable outcome" do
    schedule
    run.reload.external_metadata["automatic_scope_recovery"]["status"] = "unavailable"
    run.save!
    expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
  end

  it "keeps a bounded execution ledger separate from its one follow-up reservation" do # @spec AUTO-MERGE-015
    schedule

    request = run.reload.external_metadata.fetch("automatic_scope_recovery")
    expect(request).to include("attempts_consumed" => 0, "max_execution_attempts" => 3)
    expect(request.fetch("deadline_at")).to be_present
    expect(issue.reload.pr_followup_count).to eq(1)
  end

  it "does not revive an older unavailable producer after a completed same-head repair" do
    run
    create(:agent_run, :automatic, :completed, project:, issue:, goal: "create_pr", focus: "merge_conflict",
      source_pull_request_number: 42, result_commit_sha: "result-sha")
    expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
  end

  it "respects a human review hold" do
    issue.update!(labels: [ "paid-hold-review" ])
    expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
  end

  it "refuses a revoked requester" do
    run
    requester.membership_for(project.account).update!(role: :viewer)
    expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
  end

  it "does not bypass an active PR owner" do
    create(:agent_run, :automatic, project:, issue:, source_pull_request_number: 42, status: "running")
    expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
  end

  it "respects the PR token ceiling" do
    project.update!(max_pr_auto_continue_tokens: 1)
    run.update!(tokens_input: 2)
    expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
  end

  it "atomically rolls back the reservation when enqueue fails" do
    run
    job = ReassessAutomaticConflictScopeJob.new(run.id)
    allow(ReassessAutomaticConflictScopeJob).to receive(:new).and_return(job)
    allow(job).to receive(:enqueue).and_raise(ActiveJob::EnqueueError)
    expect { schedule }.to raise_error(ActiveJob::EnqueueError)
    expect(issue.reload.pr_followup_count).to eq(0)
    expect(run.reload.external_metadata).not_to have_key("automatic_scope_recovery")
  end

  it "schedules through the ordinary scanner after lifecycle admission" do
    run
    activity = Activities::ScanPaidPrsActivity.new
    activity.send(:live_pr_states)[issue.id] = { head_sha: "result-sha", base_sha: "base-sha" }
    expect {
      activity.send(:collect_scan_result, issue, {}, [], [], lifecycle: {
        operational_failure_breaker: false, failure_streak_limit_reached: false,
        pr_auto_continue_token_limit_reached: false, active_run_exists: false
      })
    }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once
  end

  context "with the durable GoodJob adapter" do
    around do |example|
      original = ReassessAutomaticConflictScopeJob.queue_adapter
      ReassessAutomaticConflictScopeJob.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
      example.run
    ensure
      ReassessAutomaticConflictScopeJob.queue_adapter = original
    end

    def failed_delivery(error: "ActiveJob::UnknownJobClassError: missing recovery class")
      schedule
      request = run.reload.external_metadata.fetch("automatic_scope_recovery")
      GoodJob::Job.find(request.fetch("job_id")).tap do |job|
        job.update!(performed_at: Time.current, finished_at: Time.current, error:, executions_count: 1)
      end
    end

    # @spec AUTO-MERGE-015
    it "reconciles a finished delivery left running without repeating its attempt" do
      delivery = failed_delivery(error: nil)
      run.reload.external_metadata.fetch("automatic_scope_recovery").merge!("status" => "running", "attempts_consumed" => 1)
      run.save!

      expect { schedule }.not_to change(GoodJob::Job, :count)
      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "failed", "job_id" => delivery.active_job_id, "attempts_consumed" => 1)
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    # @spec AUTO-MERGE-015
    it "leaves a running request alone while its delivery is unfinished" do
      schedule
      run.reload.external_metadata.fetch("automatic_scope_recovery")["status"] = "running"
      run.save!
      expect { schedule }.not_to change { run.reload.external_metadata }
    end

    it "keeps the existing reservation while replacement consumers are incompatible", :scope_consumer_readiness do
      delivery = failed_delivery
      original = run.reload.external_metadata.deep_dup
      consumer.update!(state: consumer.state.except("paid_scope_recovery_consumer"))

      expect { schedule }.not_to change(GoodJob::Job, :count)
      expect(run.reload.external_metadata).to eq(original)
      expect(issue.reload.pr_followup_count).to eq(1)
      expect(delivery.reload.finished_at).to be_present
    end

    it "redelivers a class-loading failure once without replenishing its allowance" do
      project.update!(max_pr_followup_runs: 1)
      delivery = failed_delivery
      2.times { schedule }
      replacement = GoodJob::Job.find(run.reload.external_metadata.fetch("automatic_scope_recovery").fetch("job_id"))
      expect(replacement.finished_at).to be_nil
      expect(delivery.reload).to have_attributes(executions_count: 1, error: "ActiveJob::UnknownJobClassError: missing recovery class")
      expect(delivery.finished_at).to be_present
      expect(issue.reload.pr_followup_count).to eq(1)
      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "job_id" => replacement.active_job_id, "status" => "queued", "delivery_recovery" => a_hash_including(
          "job_id" => delivery.active_job_id,
          "error_class" => "ActiveJob::UnknownJobClassError", "base_sha" => "base-sha"))

      replacement.update!(finished_at: Time.current, error: "ActiveJob::UnknownJobClassError: still missing")
      expect { schedule }.not_to change(GoodJob::Job, :count)
      expect(replacement.reload.finished_at).to be_present
    end

    it "binds an unstarted delivery to the current base while preserving its failed range" do
      delivery = failed_delivery
      described_class.call(project:, issue:, head_sha: "result-sha", base_sha: "new-base")
      request = run.reload.external_metadata.fetch("automatic_scope_recovery")
      expect(request).to include("base_sha" => "new-base")
      expect(request.fetch("job_id")).not_to eq(delivery.active_job_id)
      expect(request.fetch("delivery_recovery")).to include("job_id" => delivery.active_job_id, "base_sha" => "base-sha")
      expect(run.external_metadata.fetch("conflict_repair_scope_assessment")).to include("integration_base_sha" => "base-sha")
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    it "executes the original reserved assessment at most once after redelivery" do
      delivery = failed_delivery
      schedule
      result = ConflictRepairs::ReassessScope::Result.new(:refused, nil, "test refusal")
      expect(ConflictRepairs::AutomaticScopeReassessment).to receive(:call).once.and_return(result)
      replacement = GoodJob::Job.find(run.reload.external_metadata.fetch("automatic_scope_recovery").fetch("job_id"))
      delivery.reload.active_job.perform_now
      2.times { replacement.reload.active_job.perform_now }
      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")["status"]).to eq("refused")
    end

    it "does not redeliver a started request" do
      delivery = failed_delivery
      run.update!(external_metadata: run.external_metadata.deep_merge("automatic_scope_recovery" => { "status" => "running" }))
      expect { schedule }.not_to change(GoodJob::Job, :count)
      expect(delivery.reload.finished_at).to be_present
    end

    it "does not redeliver another failure class" do
      delivery = failed_delivery(error: "RuntimeError: assessment failed")
      expect { schedule }.not_to change(GoodJob::Job, :count)
      expect(delivery.reload.finished_at).to be_present
    end

    it "does not redeliver a paused project" do
      delivery = failed_delivery
      project.update!(paused: true)
      expect { schedule }.not_to change(GoodJob::Job, :count)
      expect(delivery.reload.finished_at).to be_present
    end

    %w[approved rejected].each do |status|
      it "does not redeliver after a #{status} scope decision" do
        delivery = failed_delivery
        ConflictRepairScopeEvidence.create!(agent_run: run, account: project.account, project:, issue:, requested_by: requester,
          pre_run_sha: "pre-sha", integration_base_sha: "base-sha", result_sha: "result-sha", provider_head_sha: "result-sha",
          status:, explanation: "existing decision", base_imported_paths: [], repair_authored_paths: [])
        expect { schedule }.not_to change(GoodJob::Job, :count)
        expect(delivery.reload.finished_at).to be_present
      end
    end

    it "rechecks the stored requester before redelivery" do
      delivery = failed_delivery
      requester.membership_for(project.account).update!(role: :viewer)
      expect { schedule }.not_to change(GoodJob::Job, :count)
      expect(delivery.reload.finished_at).to be_present
    end

    it "does not redeliver after the cost budget is exhausted" do
      delivery = failed_delivery
      allow(CostBudgets::Check).to receive(:call).and_return(allowed: false)
      expect { schedule }.not_to change(GoodJob::Job, :count)
      expect(delivery.reload.finished_at).to be_present
    end

    it "does not reuse a delivery belonging to another producer" do
      delivery = failed_delivery
      delivery.update!(serialized_params: delivery.serialized_params.merge("arguments" => [ run.id + 1 ]))
      expect { schedule }.not_to change(GoodJob::Job, :count)
      expect(delivery.reload.finished_at).to be_present
    end

    it "rolls back delivery recovery when GoodJob cannot enqueue" do
      delivery = failed_delivery
      replacement = ReassessAutomaticConflictScopeJob.new(run.id)
      allow(ReassessAutomaticConflictScopeJob).to receive(:new).and_return(replacement)
      allow(replacement).to receive(:enqueue).and_raise(ActiveJob::EnqueueError)
      expect { schedule }.to raise_error(ActiveJob::EnqueueError)
      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).not_to have_key("delivery_recovery")
      expect(delivery.reload.finished_at).to be_present
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    it "persists the reserved job identity in the same database transaction" do
      schedule
      request = run.reload.external_metadata.fetch("automatic_scope_recovery")
      expect(GoodJob::Job.where(active_job_id: request.fetch("job_id"), job_class: "ReassessAutomaticConflictScopeJob")).to exist
    end

    it "rolls back the job and allowance together" do
      run
      ActiveRecord::Base.transaction(requires_new: true) do
        schedule
        raise ActiveRecord::Rollback
      end
      expect(GoodJob::Job.where(job_class: "ReassessAutomaticConflictScopeJob")).not_to exist
      expect(run.reload.external_metadata).not_to have_key("automatic_scope_recovery")
      expect(issue.reload.pr_followup_count).to eq(0)
    end
  end

  context "when the admitted job executes" do
    let(:client) { instance_double(GithubClient) }
    let(:refs) { { head: "result-sha", base: "base-sha" } }
    let(:decision) do
      ConflictRepairs::AssessScope::Result.new(status: "approved", explanation: "bounded repair",
        base_imported_paths: [], repair_authored_paths: [])
    end

    before do
      allow(GithubClient).to receive(:new).and_return(client)
      allow(client).to receive_messages(pull_request_ref_oids: refs, compare_summary: { files: [] }, tree_blobs: {})
      allow(ConflictRepairs::AssessScope).to receive(:call).and_return(decision)
      schedule(base_sha: refs[:base])
    end

    def execute
      request = run.reload.external_metadata.fetch("automatic_scope_recovery")
      job = ReassessAutomaticConflictScopeJob.new(run.id)
      job.job_id = request.fetch("job_id")
      job.perform_now
    end

    it "collects complete tree evidence through the label-write-suppressing client" do # @spec AUTO-MERGE-013 AUTO-MERGE-015
      expect(project.client).to respond_to(:tree_blobs)
      expect(client).to receive(:tree_blobs).with(project.full_name, "pre-sha").ordered.and_return({})
      expect(client).to receive(:tree_blobs).with(project.full_name, "base-sha").ordered.and_return({})
      expect(client).to receive(:tree_blobs).with(project.full_name, "result-sha").ordered.and_return({})

      execute

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include("status" => "approved")
    end

    context "when the base advances after the failed push" do
      let(:refs) { { head: "result-sha", base: "new-base" } }

      # @spec AUTO-MERGE-015
      it "assesses the unchanged repair once and authorizes only the newly assessed range" do
        original = run.external_metadata.fetch("conflict_repair_scope_assessment").deep_dup
        schedule(base_sha: refs[:base])
        expect(issue.reload.pr_followup_count).to eq(1)

        execute

        expect(client).to have_received(:compare_summary).with(project.full_name, "new-base", "result-sha")
        expect(ConflictRepairScopeEvidence.find_by!(agent_run: run)).to have_attributes(
          status: "approved", integration_base_sha: "new-base", provider_head_sha: "result-sha")
        expect(run.reload.external_metadata.fetch("conflict_repair_scope_assessment")).to eq(original)
        expect(run.status).to eq("failed")
        expect(PullRequests::ConflictRepairScopeGate.call(project:, issue:, head_sha: "result-sha",
          integration_base_sha: "new-base")).to be_allowed
        expect(PullRequests::ConflictRepairScopeGate.call(project:, issue:, head_sha: "result-sha",
          integration_base_sha: "later-base")).not_to be_allowed
      end
    end

    it "caps an attempt at the end of the execution window" do # @spec AUTO-MERGE-015
      expires_at = Time.iso8601(run.reload.external_metadata.fetch("automatic_scope_recovery").fetch("deadline_at"))
      result = ConflictRepairs::ReassessScope::Result.new(:refused, nil, "test refusal")

      travel_to(expires_at - 10.seconds) do
        expect(ConflictRepairs::AutomaticScopeReassessment).to receive(:call) do |deadline:, **|
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          expect(remaining).to be_within(1).of(10)
          result
        end
        execute
      end
    end

    context "with an admitted post-push timeout artifact" do
      before do
        run.reload
        origin = 5.minutes.ago
        run.update!(status: "timeout", completed_at: origin + 120,
          external_metadata: run.external_metadata.deep_merge("conflict_repair_scope_assessment" => { "base_sha" => "pre-sha" }))
        AgentRunPhase.record!(agent_run: run, phase_key: "run_agent", phase_group: "agent",
          started_at: origin, finished_at: origin + 60)
        AgentRunPhase.record!(agent_run: run, phase_key: "push_branch", phase_group: "post",
          started_at: origin + 65, finished_at: origin + 70)
        AgentRunPhase.record!(agent_run: run, phase_key: "complete_existing_pr_run", phase_group: "post",
          started_at: origin + 75, finished_at: origin + 100, status: "failed",
          metadata: { "scope_assessment_status" => "unavailable" })
      end

      it "consumes the reserved assessment once without rewriting the timeout or allowance" do
        original = run.external_metadata.fetch("conflict_repair_scope_assessment").deep_dup
        expect(ConflictRepairs::AssessScope).to receive(:call).once.and_return(decision)

        2.times { execute }

        expect(ConflictRepairScopeEvidence.where(agent_run: run).sole).to have_attributes(status: "approved", result_sha: "result-sha")
        expect(run.reload).to have_attributes(status: "timeout", result_commit_sha: "result-sha")
        expect(run.external_metadata).to include("conflict_repair_scope_assessment" => original,
          "automatic_scope_recovery" => a_hash_including("status" => "approved"))
        expect(issue.reload.pr_followup_count).to eq(1)
      end
    end

    it "publishes separate approved evidence and preserves the original producer" do
      original = run.reload.external_metadata.fetch("conflict_repair_scope_assessment").deep_dup
      execute
      expect(ConflictRepairScopeEvidence.where(agent_run: run).last).to have_attributes(status: "approved",
        provider_head_sha: "result-sha", integration_base_sha: "base-sha", requested_by: requester)
      expect(run.reload).to have_attributes(status: "failed", result_commit_sha: "result-sha")
      expect(run.external_metadata.fetch("conflict_repair_scope_assessment")).to eq(original)
      expect(run.external_metadata.fetch("automatic_scope_recovery")["status"]).to eq("approved")
    end

    it "uses the reserved unavailable range for a replacement fenced to the current base" do
      refs[:base] = "new-base"
      request = run.reload.external_metadata.fetch("automatic_scope_recovery")
      replacement = request.merge("base_sha" => "new-base", "delivery_recovery" => {
        "base_sha" => "base-sha", "head_sha" => "result-sha", "error_class" => "ActiveJob::UnknownJobClassError"
      })
      run.update!(external_metadata: run.external_metadata.merge("automatic_scope_recovery" => replacement))
      execute
      expect(ConflictRepairScopeEvidence.where(agent_run: run).last).to have_attributes(status: "approved", integration_base_sha: "new-base")
      expect(run.reload.external_metadata.fetch("conflict_repair_scope_assessment")).to include("integration_base_sha" => "base-sha")
    end

    %w[approved rejected].each do |status|
      it "preserves a #{status} decision published before job execution" do
        ConflictRepairScopeEvidence.create!(agent_run: run, account: project.account, project:, issue:, requested_by: requester,
          pre_run_sha: "pre-sha", integration_base_sha: "base-sha", result_sha: "result-sha", provider_head_sha: "result-sha",
          status:, explanation: "existing decision", base_imported_paths: [], repair_authored_paths: [])
        expect(ConflictRepairs::AssessScope).not_to receive(:call)
        execute
        expect(ConflictRepairScopeEvidence.where(agent_run: run).count).to eq(1)
        expect(run.reload.external_metadata.fetch("automatic_scope_recovery")["status"]).to eq("refused")
      end
    end

    it "does not retry a substantive rejection hidden by a later unavailable observation" do
      %w[rejected unavailable].each do |status|
        ConflictRepairScopeEvidence.create!(agent_run: run, account: project.account, project:, issue:, requested_by: requester,
          pre_run_sha: "pre-sha", integration_base_sha: "base-sha", result_sha: "result-sha", provider_head_sha: "result-sha",
          status:, explanation: "existing observation", base_imported_paths: [], repair_authored_paths: [])
      end
      expect(ConflictRepairs::AssessScope).not_to receive(:call)
      execute
      expect(ConflictRepairScopeEvidence.where(agent_run: run).count).to eq(2)
      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")["status"]).to eq("refused")
    end

    it "refuses disabled continuation before provider work" do
      project.update!(auto_scan_prs: false)
      expect(client).not_to receive(:pull_request_ref_oids)
      execute
      expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")["status"]).to eq("refused")
    end

    # @spec AUTO-MERGE-015
    it "rebinds a moved base through the reserved retry budget before semantic work" do
      refs[:base] = "moved-base"
      expect(ConflictRepairs::AssessScope).not_to receive(:call)
      original = run.reload.external_metadata.fetch("automatic_scope_recovery")
      expect { execute }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once
      expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "queued", "attempts_consumed" => 1, "base_sha" => "moved-base",
        "deadline_at" => original.fetch("deadline_at"),
        "attempts" => [ a_hash_including("base_sha" => "base-sha") ])
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    # @spec AUTO-MERGE-015
    it "rechecks the moved base after a stale verdict without granting merge credit" do
      allow(client).to receive(:pull_request_ref_oids).and_return(refs, refs.merge(base: "moved-base"))
      expect { execute }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once
      expect(ConflictRepairScopeEvidence.where(agent_run: run).sole).to have_attributes(status: "unavailable")
      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "queued", "base_sha" => "moved-base")
      execute
      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "approved", "attempts_consumed" => 2)
      expect(ConflictRepairScopeEvidence.where(agent_run: run, status: "approved").sole.integration_base_sha).to eq("moved-base")
    end

    # @spec AUTO-MERGE-015
    it "does not retry a rejection when the base moves during verification" do
      allow(client).to receive(:pull_request_ref_oids).and_return(refs, refs.merge(base: "moved-base"))
      allow(ConflictRepairs::AssessScope).to receive(:call).and_return(decision.with(status: "rejected"))
      expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")["status"]).to eq("unavailable")
    end

    it "refuses revocation during semantic work before publication" do
      allow(ConflictRepairs::AssessScope).to receive(:call) do
        requester.membership_for(project.account).update!(role: :viewer)
        decision
      end
      execute
      expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
    end

    it "refuses automation disabled during semantic work before publication" do
      allow(ConflictRepairs::AssessScope).to receive(:call) do
        project.update!(auto_fix_merge_conflicts: false)
        decision
      end
      execute
      expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
    end

    [
      [ GithubClient::NotFoundError.new, "provider_not_found" ],
      [ GithubClient::ApiError.new("Unprocessable request", status: 422), "provider_request_rejected" ],
      [ GithubClient::ApiError.new("Forbidden", status: 403), "provider_request_rejected" ],
      [ GithubClient::ApiError.new("Unclassified provider failure"), "provider_request_rejected" ],
      [ GithubClient::Error.new("Unclassified error"), "deterministic_provider" ],
      [ GithubClient::IncompleteTreeError.new("Incomplete tree"), "deterministic_incomplete" ]
    ].each do |error, category|
      it "does not retry #{error.class} #{error.message}" do # @spec AUTO-MERGE-015
        allow(client).to receive(:pull_request_ref_oids).and_raise(error)
        expect(ConflictRepairs::AssessScope).not_to receive(:call)

        expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

        expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
          "status" => "unavailable", "failure_category" => category, "attempts_consumed" => 1)
        expect(issue.reload.pr_followup_count).to eq(1)
      end
    end

    [
      GithubClient::RateLimitError.new,
      GithubClient::ApiError.new("Temporary timeout", status: 408),
      GithubClient::ApiError.new("Temporary rate limit", status: 429),
      GithubClient::ApiError.new("Temporary server failure", status: 503)
    ].each do |error|
      it "retries classified temporary provider failure #{error.message}" do # @spec AUTO-MERGE-015
        allow(client).to receive(:pull_request_ref_oids).and_raise(error)

        expect { execute }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once

        expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
          "status" => "queued", "failure_category" => "transient_provider", "attempts_consumed" => 1)
        expect(issue.reload.pr_followup_count).to eq(1)
      end
    end

    it "does not infer a retry from an unclassified semantic explanation" do # @spec AUTO-MERGE-015
      allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
        ConflictRepairs::AssessScope::Result.new(status: "unavailable",
          explanation: "Provider comparison evidence was unavailable", base_imported_paths: [], repair_authored_paths: []))

      expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "unavailable", "failure_category" => "deterministic_unavailable")
    end

    it "does not grant a successor from timeout words in terminal evidence" do # @spec AUTO-MERGE-015
      allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
        ConflictRepairs::AssessScope::Result.new(status: "unavailable",
          explanation: "Terminal diagnostic mentions TimeoutError", base_imported_paths: [], repair_authored_paths: []))

      expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "unavailable", "failure_category" => "deterministic_unavailable")
    end

    it "keeps a typed configuration failure terminal even when its class name contains TimeoutError" do # @spec AUTO-MERGE-015
      stub_const("ScopeConfigurationTimeoutError", Class.new(AgentHarness::ConfigurationError))
      allow(ConflictRepairs::AssessScope).to receive(:call).and_call_original
      allow(Llm::Request).to receive(:call).and_raise(ScopeConfigurationTimeoutError.new("Invalid configuration"))

      expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "unavailable", "failure_category" => "invalid_configuration")
    end

    it "retains an anonymous typed timeout through the real assessor" do # @spec AUTO-MERGE-015
      allow(ConflictRepairs::AssessScope).to receive(:call).and_call_original
      allow(Llm::Request).to receive(:call).and_raise(Class.new(AgentHarness::TimeoutError).new("Deadline spent"))

      expect { execute }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "queued", "failure_category" => "transient_harness_timeout", "attempts_consumed" => 1)
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    it "retains a typed rate limit through the real assessor" do # @spec AUTO-MERGE-015
      allow(ConflictRepairs::AssessScope).to receive(:call).and_call_original
      allow(Llm::Request).to receive(:call).and_raise(AgentHarness::RateLimitError.new("Capacity unavailable"))

      expect { execute }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "queued", "failure_category" => "transient_provider", "attempts_consumed" => 1)
    end

    it "does not reuse an earlier timeout explanation as authority for a terminal second attempt" do # @spec AUTO-MERGE-015
      allow(ConflictRepairs::AssessScope).to receive(:call).and_call_original
      allow(Llm::Request).to receive(:call).and_raise(AgentHarness::TimeoutError.new("Deadline spent"))
      execute
      request = run.reload.external_metadata.fetch("automatic_scope_recovery")
      expect(request).to include("status" => "queued", "attempts_consumed" => 1)
      expect(ConflictRepairScopeEvidence.where(agent_run: run).sole.explanation).to include("TimeoutError")
      allow(Llm::Request).to receive(:call).and_return(instance_double(AgentHarness::Response, success?: false))

      travel_to(Time.iso8601(request.fetch("retry_at"))) do
        expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      end

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "unavailable", "failure_category" => "deterministic_unavailable", "attempts_consumed" => 2)
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    it "retains typed transport failure through the real assessor" do # @spec AUTO-MERGE-015
      error = AgentHarness::Error.new("Request failed", original_error: Faraday::ConnectionFailed.new("Connection lost"))
      allow(ConflictRepairs::AssessScope).to receive(:call).and_call_original
      allow(Llm::Request).to receive(:call).and_raise(error)

      expect { execute }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "queued", "failure_category" => "transient_transport", "attempts_consumed" => 1)
    end

    [ Faraday::Error, Faraday::ClientError ].each do |error_class|
      it "does not retry non-transport #{error_class}" do # @spec AUTO-MERGE-015
        allow(ConflictRepairs::AssessScope).to receive(:call).and_raise(error_class.new("TimeoutError text is not authority"))

        expect do
          expect { execute }.to raise_error(error_class)
        end.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

        expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
          "status" => "failed", "attempts_consumed" => 1)
      end
    end

    it "retries a wrapped typed transport failure" do # @spec AUTO-MERGE-015
      allow(client).to receive(:pull_request_ref_oids).and_raise(wrapped_transport_error)

      expect { execute }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "queued", "failure_category" => "transient_transport", "attempts_consumed" => 1)
    end

    def wrapped_transport_error(cause = Faraday::ConnectionFailed.new("Connection failed"))
      raise GithubClient::ApiError, "Provider request failed", cause:
    rescue GithubClient::ApiError => error
      error
    end

    it "records a timeout as a retryable unavailable attempt" do
      allow(ConflictRepairs::AssessScope).to receive(:call).and_raise(ApplicationJob::PerformTimeoutError)
      execute
      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include("status" => "queued", "reason" => "perform_timeout",
        "attempts_consumed" => 1)
      expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
    end

    it "retries a timeout once from the reserved execution budget" do # @spec AUTO-MERGE-015
      allow(ConflictRepairs::AssessScope).to receive(:call).and_raise(AgentHarness::TimeoutError)

      expect { execute }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once

      request = run.reload.external_metadata.fetch("automatic_scope_recovery")
      expect(request).to include("status" => "queued", "attempts_consumed" => 1,
        "failure_category" => "transient_harness_timeout")
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    it "does not retry deterministic truncated comparison evidence" do # @spec AUTO-MERGE-015
      allow(client).to receive(:compare_summary).and_return({ files: Array.new(ConflictRepairs::AssessScope::MAX_COMPARE_FILES) { {} } })
      allow(ConflictRepairs::AssessScope).to receive(:call).and_call_original
      expect(Llm::Request).not_to receive(:call)

      expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "unavailable", "failure_category" => "deterministic_incomplete",
        "reason" => "Repair comparison may be truncated")
    end

    [ ApplicationJob::PerformTimeoutError, AgentHarness::TimeoutError, Faraday::ConnectionFailed ].each do |error_class|
      it "refuses a successor after #{error_class} when a legacy consumer joins during assessment" do
        original = run.reload.external_metadata.fetch("automatic_scope_recovery").deep_dup
        allow(ConflictRepairs::AssessScope).to receive(:call) do
          GoodJob::Process.create!(state: consumer.state.merge("paid_scope_recovery_consumer" => {
            "protocol" => 1, "timeout_artifacts" => true, "replacement_ranges" => true
          }))
          raise error_class
        end

        expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

        request = run.reload.external_metadata.fetch("automatic_scope_recovery")
        expect(request).to include("status" => "refused", "attempts_consumed" => 1,
          "job_id" => original.fetch("job_id"), "deadline_at" => original.fetch("deadline_at"),
          "failure_category" => "consumer_capability_unavailable",
          "next_action" => "restore_compatible_scope_recovery_consumers")
        expect(request.fetch("attempts").size).to eq(1)
        expect(issue.reload.pr_followup_count).to eq(1)
        expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
      end
    end

    it "refuses a successor for transient unavailable evidence after bounded-attempt support is revoked" do
      original = run.reload.external_metadata.fetch("automatic_scope_recovery").deep_dup
      allow(client).to receive(:compare_summary) do
        consumer.update!(state: consumer.state.merge("paid_scope_recovery_consumer" =>
          ConflictRepairs::ScopeRecoveryConsumers::CAPABILITY.merge("bounded_attempts" => false)))
        raise GithubClient::RateLimitError
      end

      expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "refused", "attempts_consumed" => 1, "job_id" => original.fetch("job_id"),
        "deadline_at" => original.fetch("deadline_at"), "failure_category" => "consumer_capability_unavailable",
        "next_action" => "restore_compatible_scope_recovery_consumers")
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    def legacy_request
      request = run.reload.external_metadata.fetch("automatic_scope_recovery")
        .except("deadline_at", "attempts_consumed", "max_execution_attempts", "attempts")
      run.update!(external_metadata: run.external_metadata.merge("automatic_scope_recovery" => request))
      request
    end

    it "executes an already queued legacy delivery without reserving another follow-up" do
      original = legacy_request

      execute

      request = run.reload.external_metadata.fetch("automatic_scope_recovery")
      expect(request).to include("status" => "approved", "job_id" => original["job_id"],
        "admitted_at" => original["admitted_at"], "attempts_consumed" => 1, "max_execution_attempts" => 1)
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    it "does not restart an expired legacy admission window" do
      original = legacy_request.merge("admitted_at" => 20.minutes.ago.iso8601)
      run.update!(external_metadata: run.external_metadata.merge("automatic_scope_recovery" => original))
      expect(client).not_to receive(:pull_request_ref_oids)

      expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "exhausted", "reason" => "execution_window_elapsed", "admitted_at" => original["admitted_at"])
    end

    it "does not expand a legacy delivery's execution authority after a timeout" do
      legacy_request
      allow(ConflictRepairs::AssessScope).to receive(:call).and_raise(AgentHarness::TimeoutError)

      expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "exhausted", "attempts_consumed" => 1, "max_execution_attempts" => 1)
    end

    it "preserves consumed legacy attempt history when a deadline field is absent" do
      original = legacy_request.merge("attempts_consumed" => 1, "attempts" => [ { "number" => 1, "job_id" => "prior-delivery" } ])
      run.update!(external_metadata: run.external_metadata.merge("automatic_scope_recovery" => original))
      expect(client).not_to receive(:pull_request_ref_oids)

      expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "exhausted", "attempts_consumed" => 1, "attempts" => original["attempts"])
    end

    it "exhausts transient retries without minting another follow-up reservation" do # @spec AUTO-MERGE-015
      allow(ConflictRepairs::AssessScope).to receive(:call).and_raise(AgentHarness::TimeoutError)

      3.times do
        execute
        request = run.reload.external_metadata.fetch("automatic_scope_recovery")
        break unless request["status"] == "queued"

        allow(ReassessAutomaticConflictScopeJob).to receive(:new).and_call_original
      end

      request = run.reload.external_metadata.fetch("automatic_scope_recovery")
      expect(request).to include("status" => "exhausted", "attempts_consumed" => 3,
        "failure_category" => "transient_retry_exhausted")
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    it "propagates cancellation without publishing or renewing admission" do
      allow(ConflictRepairs::AssessScope).to receive(:call).and_raise(Interrupt)
      expect { execute }.to raise_error(Interrupt)
      expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
      expect { schedule }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      expect(run.reload).to have_attributes(status: "failed", result_commit_sha: "result-sha")
    end

    it "does not execute a replayed terminal job" do
      execute
      expect(client).not_to receive(:pull_request_ref_oids)
      execute
    end

    it "retries only a typed harness timeout category" do # @spec AUTO-MERGE-015
      allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
        ConflictRepairs::AssessScope::Result.new(status: "unavailable",
          explanation: "Scope assessment was unavailable (TimeoutError)", base_imported_paths: [], repair_authored_paths: [],
          failure_category: "transient_harness_timeout"))

      expect { execute }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "queued", "failure_category" => "transient_harness_timeout")
    end

    it "does not retry an untyped timeout explanation" do # @spec AUTO-MERGE-015
      allow(ConflictRepairs::AssessScope).to receive(:call).and_return(
        ConflictRepairs::AssessScope::Result.new(status: "unavailable",
          explanation: "Scope assessment was unavailable (TimeoutError)", base_imported_paths: [], repair_authored_paths: []))

      expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "unavailable", "failure_category" => "deterministic_unavailable")
    end

    it "retries an SSL provider failure and completes the same bounded assessment" do # @spec AUTO-MERGE-015
      allow(client).to receive(:pull_request_ref_oids).and_raise(Faraday::SSLError.new("SSL_read interrupted"))

      expect { execute }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once
      request = run.reload.external_metadata.fetch("automatic_scope_recovery")
      expect(request).to include("status" => "queued", "failure_category" => "transient_transport", "attempts_consumed" => 1)
      allow(client).to receive(:pull_request_ref_oids).and_return(refs)

      travel_to(Time.iso8601(request.fetch("retry_at"))) do
        expect { execute }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)
      end

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "approved", "attempts_consumed" => 2, "deadline_at" => request.fetch("deadline_at"))
      expect(ConflictRepairScopeEvidence.where(agent_run: run).sole).to have_attributes(status: "approved")
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    it "bounds repeated SSL provider failures by the original attempt allowance" do # @spec AUTO-MERGE-015
      allow(client).to receive(:pull_request_ref_oids).and_raise(Faraday::SSLError.new("SSL handshake interrupted"))
      original = run.reload.external_metadata.fetch("automatic_scope_recovery")

      3.times { execute }

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "exhausted", "failure_category" => "transient_retry_exhausted", "attempts_consumed" => 3,
        "deadline_at" => original.fetch("deadline_at"))
      expect(ConflictRepairScopeEvidence.where(agent_run: run)).to be_empty
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    it "retains a wrapped SSL category through the real assessor" do # @spec AUTO-MERGE-015
      error = AgentHarness::Error.new("Request failed", original_error: Faraday::SSLError.new("SSL_read interrupted"))
      allow(ConflictRepairs::AssessScope).to receive(:call).and_call_original
      allow(Llm::Request).to receive(:call).and_raise(error)

      expect { execute }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "queued", "failure_category" => "transient_transport", "attempts_consumed" => 1)
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    it "retries an SSL failure preserved as a provider API cause" do # @spec AUTO-MERGE-015
      allow(client).to receive(:pull_request_ref_oids).and_raise(wrapped_transport_error(Faraday::SSLError.new("SSL_read interrupted")))

      expect { execute }.to have_enqueued_job(ReassessAutomaticConflictScopeJob).once

      expect(run.reload.external_metadata.fetch("automatic_scope_recovery")).to include(
        "status" => "queued", "failure_category" => "transient_transport", "attempts_consumed" => 1)
      expect(issue.reload.pr_followup_count).to eq(1)
    end

    [ [ "missing", :missing ], [ "null", nil ], [ "non-object", "invalid" ] ].each do |label, value|
      it "ignores a #{label} automatic admission envelope without external work" do # @spec AUTO-MERGE-015
        metadata = run.reload.external_metadata.except("automatic_scope_recovery")
        metadata["automatic_scope_recovery"] = value unless value == :missing
        run.update!(external_metadata: metadata)
        expect(client).not_to receive(:pull_request_ref_oids)

        expect do
          ReassessAutomaticConflictScopeJob.new(run.id).perform_now
        end.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

        expect(run.reload.external_metadata).to eq(metadata)
      end
    end

    it "ignores a displaced delivery without reserving another scope attempt" do # @spec AUTO-MERGE-015
      metadata = run.reload.external_metadata.deep_dup
      job = ReassessAutomaticConflictScopeJob.new(run.id)
      job.job_id = "00000000-0000-4000-8000-000000000000"
      expect(client).not_to receive(:pull_request_ref_oids)

      expect { job.perform_now }.not_to have_enqueued_job(ReassessAutomaticConflictScopeJob)

      expect(run.reload.external_metadata).to eq(metadata)
    end
  end
end
