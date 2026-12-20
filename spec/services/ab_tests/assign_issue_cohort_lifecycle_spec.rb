# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe AbTests::AssignIssueCohort do
  let(:project) { create(:project, :inactive) }
  let(:issue) { create(:issue, project:) }
  let(:prompt) { create(:prompt, :with_version, project:, slug: "coding.issue_implementation") }
  let(:repair_prompt) { create(:prompt, :with_version, project:, slug: "coding.pr_review_rebase") }
  let(:experiment) { create(:ab_test, prompt:, assignment_unit: "issue") }
  let(:control) do
    create(:ab_test_variant, ab_test: experiment, is_control: true,
      prompt_version: prompt.current_version, repair_prompt_version: repair_prompt.current_version)
  end
  let(:treatment) do
    create(:ab_test_variant, ab_test: experiment,
      repair_prompt_version: create(:prompt_version, prompt: repair_prompt, version: 2,
        template: "Experimental repair {{priority_list}}", variables: []))
  end

  before do
    control
    treatment
    experiment.start!
    allow(Experiments::AssignmentPicker).to receive(:pick).and_return(treatment)
  end

  def implementation
    create(:agent_run, :queued, project:, issue:, goal: "create_pr")
  end

  # @spec PROMPT-EVOLUTION-007
  it "preserves the rendered repair and its version through real preparation retries" do
    first = implementation
    first.update!(status: "failed", pull_request_number: 42)
    repair = create(:agent_run, :queued, project:, issue:, source_pull_request_number: 42)
    client = instance_double(GithubClient)
    pr = OpenStruct.new(title: "A fix", body: "Fixes the issue", head: OpenStruct.new(ref: "fix", sha: "abc123"), base: OpenStruct.new(ref: "main"))
    allow(GithubClient).to receive(:new).and_return(client)
    allow(client).to receive_messages(pull_request: pr, check_runs_for_ref: [], review_threads: [],
      pull_request_reviews: [], pull_request_review_comments: [], recent_issue_comments: [])

    activity = Activities::PreparePrPromptActivity.new
    2.times do
      result = activity.execute(agent_run_id: repair.id)
      repair.reload
      expect(repair.custom_prompt).to include("Experimental repair")
      expect(repair.prompt_version_id).to eq(treatment.repair_prompt_version_id)
      expect(result[:prompt_version_id]).to eq(treatment.repair_prompt_version_id)
    end
  end

  # @spec PROMPT-EVOLUTION-008
  it "preserves known tokens when elapsed time is unavailable" do
    run = implementation
    run.update!(status: "timeout", completed_at: Time.current, duration_seconds: nil, tokens_input: 100, tokens_output: 20)
    row = AbTests::DeliveryReport.call(ab_test: experiment)[:cohorts].sole
    expect(row).to include(tokens: 120, seconds: 0, time_missing: 1, tokens_missing: 0, failed_runs: 1)
  end

  # @spec PROMPT-EVOLUTION-008
  it "preserves known elapsed time when token usage is unavailable" do
    run = implementation
    run.update!(status: "failed", completed_at: Time.current, duration_seconds: 42, tokens_input: nil, tokens_output: nil)
    row = AbTests::DeliveryReport.call(ab_test: experiment)[:cohorts].sole
    expect(row).to include(tokens: 0, seconds: 42, time_missing: 0, tokens_missing: 1)
  end

  # @spec PROMPT-EVOLUTION-007
  it "allows the owning experiment to remove its dependent cohort history" do
    implementation
    expect { experiment.destroy! }.not_to raise_error
    expect(AbTestCohort.where(ab_test_id: experiment.id)).not_to exist
    expect(AbTestAssignment.where(ab_test_id: experiment.id)).not_to exist
  end

  # @spec PROMPT-EVOLUTION-007
  it "does not leave quality recovery waiting for an issue experiment to auto-complete" do
    action = create(:quality_recovery_action, project:, action_type: "prompt_evolution", status: "executing")
    PromptEvolutionJob.perform_now(project_id: project.id, prompt_id: prompt.id, recovery_action_id: action.id, failure_only: true)
    expect(action.reload.status).to eq("failed")
    expect(action.result["ab_test_id"]).to be_nil
  end

  # @spec PROMPT-EVOLUTION-007
  it "rejects an issue experiment if automatic evolution races with its start" do
    expect do
      Activities::CreateEvolutionAbTestActivity.new.execute(prompt_id: prompt.id, variant_version_ids: [ treatment.prompt_version_id ])
    end.to raise_error(Temporalio::Error::ApplicationError, /issue.*experiment/i) { |error|
      expect(error.non_retryable).to be(true)
    }
    expect(experiment.reload).to be_running
  end

  # @spec PROMPT-EVOLUTION-007
  it "allows issue cleanup to remove enrollment history without orphaning assignments" do
    run = implementation
    expect { issue.destroy! }.not_to raise_error
    expect(run.reload.issue_id).to be_nil
    expect(AbTestCohort.where(issue_id: issue.id)).not_to exist
    expect(AbTestAssignment.where(agent_run_id: run.id)).not_to exist
  end

  # @spec PROMPT-EVOLUTION-007
  it "records the selected implementation version in the creation phase" do
    result = Activities::CreateAgentRunActivity.new.execute(project_id: project.id, issue_id: issue.id, goal: "create_pr")
    run = AgentRun.find(result[:agent_run_id])
    expect(run.prompt_version_id).to eq(treatment.prompt_version_id)
    phase = run.agent_run_phases.find_by!(phase_key: "create_agent_run")
    expect(phase.metadata["prompt_version_id"]).to eq(treatment.prompt_version_id)
  end

  # @spec PROMPT-EVOLUTION-007
  it "does not enroll an untrusted implementation request" do
    issue.update!(github_creator_login: "untrusted-author")
    run = implementation
    expect(run.ab_test_assignments).to be_empty
    expect(run.prompt_version_id).to be_nil
  end
end
