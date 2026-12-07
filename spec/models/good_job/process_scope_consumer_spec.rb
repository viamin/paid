# frozen_string_literal: true

require "rails_helper"
require "socket"

# @spec AUTO-MERGE-015
RSpec.describe GoodJob::Process, :scope_consumer_readiness do
  let(:state) do
    { "hostname" => Socket.gethostname, "pid" => Process.pid,
      "schedulers" => [ { "queues" => "default", "max_threads" => 1 } ] }
  end

  it "advertises loaded timeout and replacement support in its own heartbeat" do
    process = described_class.create!(id: GoodJob.capsule.tracker.process_id, state:)

    expect(process.reload.state["paid_scope_recovery_consumer"]).to eq(
      "protocol" => 3, "timeout_artifacts" => true, "replacement_ranges" => true, "bounded_attempts" => true,
      "typed_failures" => true, "shared_deadline" => true)
  end

  it "does not advertise a shared deadline when the loaded text route is legacy" do
    stub_const("Llm::Request::DEADLINE_PROTOCOL", 0)
    process = described_class.create!(id: GoodJob.capsule.tracker.process_id, state:)

    expect(process.reload.state["paid_scope_recovery_consumer"]).to be_nil
  end

  it "does not advertise typed failure support from an older loaded assessor" do
    stub_const("ConflictRepairs::AssessScope::SCOPE_RECOVERY_PROTOCOL", 0)
    process = described_class.create!(id: GoodJob.capsule.tracker.process_id, state:)

    expect(process.reload.state["paid_scope_recovery_consumer"]).to be_nil
  end

  it "does not advertise compatible support when a loaded component is older" do
    stub_const("ConflictRepairs::ReassessScope::SCOPE_RECOVERY_PROTOCOL", 0)
    process = described_class.create!(id: GoodJob.capsule.tracker.process_id, state:)

    expect(process.reload.state["paid_scope_recovery_consumer"]).to be_nil
  end

  it "does not advertise retry-budget support from a loaded single-attempt job" do
    stub_const("ReassessAutomaticConflictScopeJob::SCOPE_RECOVERY_PROTOCOL", 1)
    process = described_class.create!(id: GoodJob.capsule.tracker.process_id, state:)

    expect(process.reload.state["paid_scope_recovery_consumer"]).to be_nil
  end

  it "does not stamp another process with the observer's capabilities" do
    process = described_class.create!(id: GoodJob.capsule.tracker.process_id, state: state.merge("pid" => Process.pid + 10_000))

    expect(process.reload.state).not_to have_key("paid_scope_recovery_consumer")
  end

  it "does not inherit replacement support from the manual handler" do
    hide_const("ConflictRepairs::AutomaticScopeReassessment::SCOPE_RECOVERY_PROTOCOL")
    process = described_class.create!(id: GoodJob.capsule.tracker.process_id, state:)

    expect(process.reload.state["paid_scope_recovery_consumer"]).to be_nil
  end

  it "does not stamp a different capsule with a colliding host and PID" do
    process = described_class.create!(state:)

    expect(process.reload.state).not_to have_key("paid_scope_recovery_consumer")
  end
end
