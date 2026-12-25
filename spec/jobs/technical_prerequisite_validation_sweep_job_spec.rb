# frozen_string_literal: true

require "rails_helper"

RSpec.describe TechnicalPrerequisiteValidationSweepJob do
  # @spec PARTIAL-CLOSEOUT-067
  it "wakes the shared scheduler once for queued native work across tenants" do
    account = create(:account)
    project = create(:project, account:)
    create(:agent_run, :queued, project:, synthetic: true,
      goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL)
    create(:agent_run, :queued, synthetic: true,
      goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL)
    create(:agent_run, :completed, project:, synthetic: true,
      goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL)
    create(:agent_run, :queued, project:, synthetic: false,
      goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL)
    create(:agent_run, :queued, project:, synthetic: true,
      goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL)

    expect { described_class.perform_now }.to have_enqueued_job(ProcessRunQueueJob).exactly(:once)
    expect(TechnicalPrerequisiteValidationJob).not_to have_been_enqueued
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "continues after a bounded page without dropping later queued runs" do
    project = create(:project)
    runs = create_list(:agent_run, 3, :queued, project:, synthetic: true,
      goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL)
    stub_const("TechnicalPrerequisiteValidationSweepJob::BATCH_SIZE", 2)

    expect { described_class.perform_now }.to have_enqueued_job(described_class)
      .with(after_run_id: runs.second.id, through_run_id: runs.last.id)
    expect(ProcessRunQueueJob).to have_been_enqueued.exactly(:once)

    clear_enqueued_jobs
    expect { described_class.perform_now(after_run_id: runs.second.id, through_run_id: runs.last.id) }
      .to have_enqueued_job(ProcessRunQueueJob).exactly(:once)
  end
end
