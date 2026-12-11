# frozen_string_literal: true

require "rails_helper"

RSpec.describe TechnicalPrerequisites::StartProjectValidation do
  let(:project) { create(:project) }
  let(:issue) { create(:issue, project:) }
  let(:actor) { create(:user, :owner, account: project.account) }
  let(:requirement) { create(:pre_commit_requirement, project:, account: project.account, run_before_commit: false) }

  def queue_validation(**overrides)
    described_class.call(**{ project:, issue:, actor:, requirement:, revision: "a" * 40,
      criterion: "Bounded delegation preflight" }.merge(overrides))
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "queues an attributed pinned validation without inventing an implementation run" do
    result = nil
    expect { result = queue_validation }.to change(AgentRun, :count).by(1)

    expect(result).to be_success
    expect(result.agent_run).to have_attributes(project:, issue:, initiating_user: actor,
      goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL, synthetic: true, status: "queued", base_commit_sha: "a" * 40)
    expect(result.agent_run.external_metadata.fetch(TechnicalPrerequisites::RECIPE_KEY)).to include(
      "source_kind" => "project_revision", "criterion" => "Bounded delegation preflight", "command" => requirement.command)
    expect(result.agent_run.external_metadata.fetch(TechnicalPrerequisites::RECIPE_KEY)).not_to have_key("source_run_id")
    expect(ProcessRunQueueJob).to have_been_enqueued
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "rejects an actor outside the project tenant" do
    expect { expect(queue_validation(actor: create(:user, account: create(:account)))).not_to be_success }
      .not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "rejects an issue outside the project and a floating revision" do
    expect(queue_validation(issue: create(:issue))).not_to be_success
    expect(queue_validation(revision: "main")).not_to be_success
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "requires an enabled reviewed recipe and refuses performance recipes" do
    requirement.update!(enabled: false)
    expect(queue_validation).not_to be_success
    requirement.update!(enabled: true, check_type: "performance_measurement")
    expect(queue_validation).not_to be_success
  end
end
