# frozen_string_literal: true

require "rails_helper"

RSpec.describe Activities::ParkSourceClosureRecoveryActivity do
  include ActiveJob::TestHelper

  let(:agent_run) do
    create(:agent_run, :running, branch_name: "agent/recovery",
      result_commit_sha: "a" * 40)
  end

  around do |example|
    original_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    clear_enqueued_jobs
    example.run
  ensure
    clear_enqueued_jobs
    ActiveJob::Base.queue_adapter = original_adapter
  end

  # @spec PARTIAL-CLOSEOUT-045
  it "leaves deterministic branch mismatches for manual retry" do
    expect {
      described_class.new.execute(
        agent_run_id: agent_run.id, category: "branch_mismatch", attempts: 3, auto_retry: false
      )
    }.not_to have_enqueued_job(SourceClosureRecoveryJob)

    expect(agent_run.reload).to be_waiting_recovery
    expect(agent_run.reconciliation.dig("source_closure_recovery", "next_retry_at")).to be_nil
  end

  # @spec PARTIAL-CLOSEOUT-073
  it "retains bounded expected and observed identities for a moved branch" do
    described_class.new.execute(
      agent_run_id: agent_run.id, category: "branch_mismatch", attempts: 3, auto_retry: false,
      revision_observation: { expected_head_sha: "a" * 40, observed_head_sha: "b" * 40, comparison: "moved" }
    )

    expect(agent_run.reload.reconciliation.dig("source_closure_recovery", "revision_observation")).to eq(
      "expected_head_sha" => "a" * 40, "observed_head_sha" => "b" * 40, "comparison" => "moved"
    )
  end

  # @spec PARTIAL-CLOSEOUT-044
  it "automatically retries recoverable assessment failures" do
    expect {
      described_class.new.execute(agent_run_id: agent_run.id, category: "transport_error", attempts: 3)
    }.to have_enqueued_job(SourceClosureRecoveryJob).with(agent_run.id, expected_retry_at: kind_of(String))
  end
end
