# frozen_string_literal: true

require "rails_helper"

# @spec PARTIAL-CLOSEOUT-067
RSpec.describe StaleRunDetectorJob do
  around do |example|
    original_adapter = ProcessRunQueueJob.queue_adapter
    ProcessRunQueueJob.queue_adapter = ActiveJob::Base.queue_adapter
    example.run
  ensure
    ProcessRunQueueJob.queue_adapter = original_adapter
  end

  def reserve_native(goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL, age: 20.minutes)
    run = create(:agent_run, synthetic: true, agent_type: "internal_agent", goal:,
      base_commit_sha: "a" * 40, external_metadata: { "retained" => "evidence" })
    TechnicalPrerequisites::ExecutionAdmission.dispatch(agent_run: run, host: "remote")
    run.update_columns(provisioning_started_at: age.ago, updated_at: age.ago)
    run
  end

  [ AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL, AgentRun::CLOSEOUT_VERIFICATION_GOAL ].each do |goal|
    it "recovers an unstarted #{goal} dispatch without replacing its identity or allowance" do
      run = reserve_native(goal:)
      original = run.attributes.slice("base_commit_sha", "trigger_type", "pr_followup_count", "closeout_verification_generation")
      old_dispatch = run.external_metadata.fetch("native_queue_dispatch").fetch("id")
      expect { described_class.perform_now }.to have_enqueued_job(ProcessRunQueueJob)

      expect(run.reload).to have_attributes(status: "queued", started_at: nil,
        provisioning_started_at: nil, container_host: nil, stale_requeue_count: 1)
      expect(run.attributes.slice(*original.keys)).to eq(original)
      expect(run.external_metadata["retained"]).to eq("evidence")
      expect(run.external_metadata).not_to have_key("native_queue_dispatch")
      expect(run.external_metadata).not_to have_key("planned_container_host")
      expect(AgentRun.capacity_inflight_for_host("remote").where(id: run.id)).not_to exist

      TechnicalPrerequisites::ExecutionAdmission.dispatch(agent_run: run, host: "remote")
      new_dispatch = run.external_metadata.fetch("native_queue_dispatch").fetch("id")
      expect(new_dispatch).not_to eq(old_dispatch)
      expect(TechnicalPrerequisites::ExecutionAdmission.claim(agent_run: run, dispatch_id: old_dispatch)).to be(false)
      run.with_lock do
        expect(TechnicalPrerequisites::ExecutionAdmission.claim(agent_run: run, dispatch_id: new_dispatch)).to be(true)
      end
    end
  end

  it "preserves a recent dispatch" do
    run = reserve_native(age: 1.minute)
    described_class.perform_now
    expect(run.reload).to have_attributes(status: "running", started_at: nil, stale_requeue_count: 0)
  end

  it "preserves an execution that already consumed its dispatch" do
    run = reserve_native
    identifier = run.external_metadata.fetch("native_queue_dispatch").fetch("id")
    run.with_lock { TechnicalPrerequisites::ExecutionAdmission.claim(agent_run: run, dispatch_id: identifier) }
    described_class.perform_now
    expect(run.reload).to have_attributes(status: "running", stale_requeue_count: 0)
    expect(run.started_at).to be_present
  end

  it "bounds repeated lost deliveries using the existing stale requeue budget" do
    run = reserve_native
    run.update_columns(stale_requeue_count: AgentRun::MAX_STALE_REQUEUES)
    described_class.perform_now
    expect(run.reload.status).to eq("timeout")
    expect(run.stale_requeue_count).to eq(AgentRun::MAX_STALE_REQUEUES)
    expect(AgentRun.capacity_inflight_for_host("remote").where(id: run.id)).not_to exist
  end

  it "reloads a stale candidate after the worker consumes its dispatch" do
    run = reserve_native
    candidate = AgentRun.find(run.id)
    identifier = run.external_metadata.fetch("native_queue_dispatch").fetch("id")
    run.with_lock { TechnicalPrerequisites::ExecutionAdmission.claim(agent_run: run, dispatch_id: identifier) }

    result = TechnicalPrerequisites::ExecutionAdmission.recover_stale_dispatch(agent_run: candidate,
      before: described_class::CLAIMED_TIMEOUT.ago)

    expect(result).to eq(:skip)
    expect(run.reload).to have_attributes(status: "running", stale_requeue_count: 0)
    expect(run.external_metadata.dig("native_queue_dispatch", "state")).to eq("executing")
  end

  it "does not release a reservation with an owned container" do
    run = reserve_native
    run.update_columns(container_id: "owned-container")
    described_class.perform_now
    expect(run.reload).to have_attributes(status: "running", container_id: "owned-container", stale_requeue_count: 0)
  end

  it "leaves a live-target closeout observation outside native dispatch recovery" do
    run = reserve_native(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL)
    run.update_columns(closeout_target_revision: "b" * 40)
    described_class.perform_now
    expect(run.reload).to have_attributes(status: "running", stale_requeue_count: 0)
  end
end
