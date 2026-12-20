# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe AbTests::AssignIssueCohort do
  let(:project) { create(:project, :inactive) }
  let(:issue) { create(:issue, project:) }
  let(:prompt) { create(:prompt, :with_version, project:, slug: "coding.issue_implementation") }
  let(:repair_prompt) { create(:prompt, :with_version, project:, slug: "coding.pr_review_rebase") }
  let(:experiment) { create(:ab_test, prompt:, assignment_unit: "issue", status: "draft") }
  let(:control) do
    create(:ab_test_variant, ab_test: experiment, is_control: true,
      prompt_version: prompt.current_version, repair_prompt_version: repair_prompt.current_version)
  end
  let!(:treatment) do
    create(:ab_test_variant, ab_test: experiment,
      repair_prompt_version: create(:prompt_version, prompt: repair_prompt, version: 2, template: "Repair treatment {{priority_list}}", variables: []))
  end

  before do
    control
    experiment.start!
    allow(Experiments::AssignmentPicker).to receive(:pick).and_return(treatment)
  end

  def implementation(**attributes)
    create(:agent_run, :queued, project:, issue:, goal: "create_pr", **attributes)
  end

  # @spec PROMPT-EVOLUTION-007
  it "enrolls a new issue once and renders its assigned implementation" do
    run = implementation
    expect(AbTestCohort.where(ab_test: experiment, issue:).count).to eq(1)
    expect(run.reload.prompt_version).to eq(treatment.prompt_version)
    expect(Prompts::BuildForIssue.call(issue:, project:, agent_run: run)).to include(treatment.prompt_version.template.split(" {{").first)
  end

  # @spec PROMPT-EVOLUTION-007
  it "retains membership through retries and published PR repairs without changing review prompts" do
    first = implementation
    first.update!(status: "failed", pull_request_number: 99)
    pr = create(:issue, project:, is_pull_request: true, github_number: 99)
    experiment.cancel!
    review = create(:agent_run, :queued, project:, issue: pr, goal: "review", source_pull_request_number: 99)
    expect(review.ab_test_assignments.sole.ab_test_cohort).to eq(first.ab_test_assignments.sole.ab_test_cohort)
    expect(review.prompt_version_id).to be_nil
    expect(described_class.prompt_version_for(review)).to be_nil
    review.update!(status: "failed")
    repair = create(:agent_run, :queued, project:, issue: pr, source_pull_request_number: 99)
    expect(repair.ab_test_assignments.sole.ab_test_variant).to eq(treatment)
    expect(described_class.prompt_version_for(repair)).to be_nil
  end

  # @spec PROMPT-EVOLUTION-007
  it "uses the paired repair version for PR followups" do
    first = implementation
    first.update!(status: "failed", pull_request_number: 101)
    repair = create(:agent_run, :queued, project:, issue:, source_pull_request_number: 101)
    expect(described_class.prompt_version_for(repair)).to eq(treatment.repair_prompt_version)
    expect(repair.reload.prompt_version).to eq(treatment.repair_prompt_version)
    expect(repair.ab_test_assignments.sole.ab_test_cohort_id).to eq(first.ab_test_assignments.sole.ab_test_cohort_id)
  end

  # @spec PROMPT-EVOLUTION-007
  it "does not enroll work that already had an implementation before experiment start" do
    experiment.update_column(:status, "draft")
    first = implementation
    first.update!(status: "failed")
    experiment.update_columns(status: "running", started_at: Time.current)
    run = implementation
    expect(run.ab_test_assignments).to be_empty
  end

  # @spec PROMPT-EVOLUTION-007
  it "excludes synthetic, custom and TDD-governed initial work" do
    run = implementation(custom_prompt: "Explicit operator instructions")
    expect(run.ab_test_assignments).to be_empty
    other_issue = create(:issue, project:)
    synthetic = implementation(issue: other_issue, synthetic: true)
    expect(synthetic.ab_test_assignments).to be_empty
    governed = implementation(issue: create(:issue, project:), tdd_phase: "test_writing")
    expect(governed.ab_test_assignments).to be_empty
  end

  # @spec PROMPT-EVOLUTION-007
  it "retains cohort membership without stamping custom or external followup work" do
    enrolled = implementation
    enrolled.update!(status: "failed")

    [
      { custom_prompt: "Explicit operator instructions" },
      { execution_origin: "external", external_source_key: "cursor", external_run_key: "run-1" }
    ].each do |attributes|
      run = implementation(**attributes)
      expect(run.ab_test_assignments).to be_present
      expect(run.reload.prompt_version_id).to be_nil
      run.update!(status: "failed")
    end
  end

  # @spec PROMPT-EVOLUTION-007
  it "rejects a cohort attached to another project's issue" do
    run = implementation
    cohort = run.ab_test_assignments.sole.ab_test_cohort
    cohort.issue = create(:issue, project: create(:project, :inactive))
    expect(cohort).not_to be_valid
  end

  # @spec PROMPT-EVOLUTION-007
  it "freezes paired prompt versions once a cohort exists" do
    implementation
    treatment.repair_prompt_version = create(:prompt_version, prompt: repair_prompt, version: 3)
    expect(treatment).not_to be_valid
    experiment.observation_window_days = 30
    expect(experiment).not_to be_valid
  end

  # @spec PROMPT-EVOLUTION-008
  it "retains open unpublished cohorts in the report denominator" do
    run = implementation
    report = AbTests::DeliveryReport.call(ab_test: experiment)
    arm = report.fetch(:variants).find { |v| v[:id] == treatment.id }
    expect(arm).to include(cohorts: 1, merged: 0, observing: 1, runs: 1)
    expect(report[:cohorts].sole).to include(issue_id: issue.id, outcome: "unpublished")
    expect(run.ab_test_assignments.sole.quality_score).to be_nil
  end

  # @spec PROMPT-EVOLUTION-008
  it "counts failed attempts and marks a matured closed-unmerged cohort without inventing merge time" do
    run = implementation
    run.update!(status: "failed", duration_seconds: 42, tokens_input: 100, tokens_output: 20,
      completed_at: Time.current, pull_request_number: 77)
    create(:issue, project:, github_number: 77, is_pull_request: true, github_state: "closed", closed_at: Time.current, pr_review_phase: "draft")
    cohort = run.ab_test_assignments.sole.ab_test_cohort
    report = AbTests::DeliveryReport.call(ab_test: experiment, now: cohort.observation_ends_at + 1.second)
    expect(report[:variants].find { |v| v[:id] == treatment.id }).to include(cohorts: 1, merged: 0, observing: 0, runs: 1, tokens: 120)
    expect(report[:cohorts].sole).to include(outcome: "closed_unmerged", merged_at: nil)
  end

  # @spec PROMPT-EVOLUTION-008
  it "attributes a persisted pull request URL rather than a colliding repository number" do
    run = implementation
    run.update!(pull_request_number: 78, pull_request_url: "https://github.com/fork/repo/pull/78")
    create(:issue, project:, github_number: 78, is_pull_request: true, github_state: "open",
      github_html_url: "https://github.com/fork/repo/pull/78")
    create(:issue, project:, github_number: 78, is_pull_request: true, github_state: "closed",
      github_html_url: "https://github.com/upstream/repo/pull/78", pr_review_phase: "merged", closed_at: Time.current)

    expect(AbTests::DeliveryReport.call(ab_test: experiment)[:cohorts].sole).to include(outcome: "open", merged_at: nil)
  end

  # @spec PROMPT-EVOLUTION-008
  it "leaves a number-only pull request outcome unknown when repositories collide" do
    run = implementation
    run.update!(pull_request_number: 79)
    create(:issue, project:, github_number: 79, is_pull_request: true, github_state: "open",
      github_html_url: "https://github.com/fork/repo/pull/79")
    create(:issue, project:, github_number: 79, is_pull_request: true, github_state: "closed",
      github_html_url: "https://github.com/upstream/repo/pull/79", pr_review_phase: "merged", closed_at: Time.current)

    expect(AbTests::DeliveryReport.call(ab_test: experiment)[:cohorts].sole).to include(outcome: "unpublished", merged_at: nil)
  end

  # @spec PROMPT-EVOLUTION-008
  it "does not auto-complete or promote lifecycle experiments from per-run quality" do
    implementation
    expect(experiment).not_to be_sufficient_samples
    expect { AbTests::PromoteWinner.call(ab_test: experiment) }.to raise_error(ArgumentError, /delivery/i)
  end

  # @spec PROMPT-EVOLUTION-007
  it "is idempotent and enforces unique enrollment in the database" do
    run = implementation
    cohort = run.ab_test_assignments.sole.ab_test_cohort
    expect { described_class.call(agent_run: run) }.not_to change(AbTestAssignment, :count)
    expect do
      AbTestCohort.transaction(requires_new: true) do
        AbTestCohort.insert_all!([ cohort.attributes.except("id") ])
      end
    end.to raise_error(ActiveRecord::RecordNotUnique)
  end

  # @spec PROMPT-EVOLUTION-007
  it "does not let foreign variants replace an existing cohort identity in the database" do
    run = implementation
    cohort = run.ab_test_assignments.sole.ab_test_cohort
    other = create(:ab_test_variant)
    expect do
      AbTestCohort.transaction(requires_new: true) do
        cohort.update_columns(ab_test_variant_id: other.id)
      end
    end.to raise_error(ActiveRecord::InvalidForeignKey)
  end

  # @spec PROMPT-EVOLUTION-007
  it "refuses to start an issue experiment with no configured arms" do
    experiment.cancel!
    unconfigured = create(:ab_test, prompt:, assignment_unit: "issue")
    expect { unconfigured.start! }.to raise_error(ActiveRecord::RecordInvalid, /control and treatment/)
  end

  # @spec PROMPT-EVOLUTION-008
  it "retains pending runs and excludes usage completed after the observation window" do
    run = implementation
    cohort = run.ab_test_assignments.sole.ab_test_cohort
    run.update!(status: "completed", completed_at: cohort.observation_ends_at + 1.hour,
      duration_seconds: 100, tokens_input: 150, tokens_output: 50)
    report = AbTests::DeliveryReport.call(ab_test: experiment, now: cohort.observation_ends_at + 1.day)
    expect(report[:cohorts].sole).to include(runs: 1, tokens: 0, seconds: 0, time_missing: 1, tokens_missing: 1)
  end

  # @spec PROMPT-EVOLUTION-008
  it "reports missing merge timestamps explicitly" do
    run = implementation
    run.update!(status: "completed", pull_request_number: 888)
    pr = create(:issue, project:, github_number: 888, is_pull_request: true,
      github_state: "closed", pr_review_phase: "merged", closed_at: nil)
    pr.update_column(:closed_at, nil)
    report = AbTests::DeliveryReport.call(ab_test: experiment)
    expect(report[:cohorts].sole).to include(outcome: "merge_time_unavailable", merged_at: nil)
  end

  # @spec PROMPT-EVOLUTION-008
  it "compares matured windows while counting every attempt before merge" do
    run = implementation
    run.update!(status: "failed", pull_request_number: 889)
    repair = create(:agent_run, :queued, project:, issue:, source_pull_request_number: 889)
    repair.update!(status: "completed")
    cohort = run.ab_test_assignments.sole.ab_test_cohort
    merged_at = Time.current
    create(:issue, project:, github_number: 889, is_pull_request: true,
      github_state: "closed", pr_review_phase: "merged", closed_at: merged_at)
    report = AbTests::DeliveryReport.call(ab_test: experiment, now: cohort.observation_ends_at + 1.day)
    expect(report[:variants].find { |v| v[:id] == treatment.id }).to include(
      cohorts: 1, matured: 1, merged: 1, merged_within_window: 1, runs: 2, runs_to_merge: 2.0)
  end

  # @spec PROMPT-EVOLUTION-008
  it "ignores per-run quality for issue experiment aggregation" do
    run = implementation
    AbTests::RecordResult.call(ab_test: experiment, agent_run: run, quality_score: 0.9)
    AbTestAnalysisJob.perform_now(experiment.id)
    expect(treatment.reload.sample_count).to eq(0)
    expect(run.ab_test_assignments.sole.quality_score).to be_nil
    expect { AbTests::Analyze.call(ab_test: experiment) }.to raise_error(ArgumentError, /delivery/)
  end

  # @spec PROMPT-EVOLUTION-007
  it "enforces cohort visibility through tenant row-level security" do
    run = implementation
    cohort_id = run.ab_test_assignments.sole.ab_test_cohort_id
    other_account = create(:account)
    TenantContext.with(other_account) do
      expect(AbTestCohort.where(id: cohort_id)).not_to exist
    end
    TenantContext.with(project.account) do
      expect(AbTestCohort.where(id: cohort_id)).to exist
    end
  end

  # @spec PROMPT-EVOLUTION-007
  it "preserves creation change tracking for scheduling callbacks" do
    run = implementation
    expect(run.saved_change_to_id).to eq([ nil, run.id ])
    expect(run.prompt_version).to eq(treatment.prompt_version)
  end

  # @spec PROMPT-EVOLUTION-007
  it "renders paired repairs and drops stale treatment after cancellation" do
    first = implementation
    first.update!(status: "failed", pull_request_number: 42)
    repair_run = create(:agent_run, :queued, project:, issue:, source_pull_request_number: 42)
    client = instance_double(GithubClient)
    pr = OpenStruct.new(title: "A fix", body: "Fixes the issue", head: OpenStruct.new(ref: "fix", sha: "abc123"), base: OpenStruct.new(ref: "main"))
    allow(client).to receive_messages(pull_request: pr, check_runs_for_ref: [], review_threads: [],
      pull_request_reviews: [], pull_request_review_comments: [], recent_issue_comments: [])
    args = { project:, pr_number: 42, github_client: client, rebase_succeeded: true,
      lint_command: "bin/lint", test_command: "bundle exec rspec spec/models/example_spec.rb",
      issue:, agent_run: repair_run, prompt_version: treatment.repair_prompt_version }
    expect(Prompts::BuildForPr.call(**args)).to include("Repair treatment")
    experiment.cancel!
    expect(Prompts::BuildForPr.call(**args)).not_to include("Repair treatment")
  end

  # @spec PROMPT-EVOLUTION-007
  it "inherits PR lineage even when a followup has no issue association" do
    first = implementation
    first.update!(status: "failed", pull_request_number: 99)
    followup = create(:agent_run, :queued, project:, issue: nil, source_pull_request_number: 99)
    expect(followup.ab_test_assignments.sole.ab_test_cohort).to eq(first.ab_test_assignments.sole.ab_test_cohort)
    expect(described_class.prompt_version_for(followup)).to eq(treatment.repair_prompt_version)
  end
end
