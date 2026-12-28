# frozen_string_literal: true

require "rails_helper"

RSpec.describe AbTestAssignment do
  # @spec PROMPT-EVOLUTION-007
  it "reports a missing run as a validation error for cohort assignments" do
    project = create(:project, :inactive)
    prompt = create(:prompt, :with_version, project:, slug: "coding.issue_implementation")
    repair_prompt = create(:prompt, :with_version, project:, slug: "coding.pr_review_rebase")
    test = create(:ab_test, prompt:, assignment_unit: "issue")
    variant = create(:ab_test_variant, ab_test: test, repair_prompt_version: repair_prompt.current_version)
    cohort = AbTestCohort.create!(ab_test: test, ab_test_variant: variant, issue: create(:issue, project:),
      enrolled_at: Time.current, observation_ends_at: 14.days.from_now)
    assignment = described_class.new(ab_test: cohort.ab_test, ab_test_variant: cohort.ab_test_variant,
      ab_test_cohort: cohort)

    expect(assignment).not_to be_valid
    expect(assignment.errors[:agent_run]).to be_present
  end

  describe "associations" do
    it { is_expected.to belong_to(:ab_test) }
    it { is_expected.to belong_to(:ab_test_variant) }
    it { is_expected.to belong_to(:agent_run) }
  end

  describe "validations" do
    it "enforces uniqueness of agent_run per ab_test" do
      project = create(:project, :inactive)
      run = create(:agent_run, project:)
      test = create(:ab_test, prompt: create(:prompt, :with_version, project:))
      variant = create(:ab_test_variant, ab_test: test)
      assignment = create(:ab_test_assignment, ab_test: test, ab_test_variant: variant, agent_run: run)
      duplicate = build(:ab_test_assignment,
        ab_test: assignment.ab_test,
        ab_test_variant: assignment.ab_test_variant,
        agent_run: assignment.agent_run)

      expect(duplicate).not_to be_valid
      expect(duplicate.errors[:agent_run_id]).to be_present
    end
  end
end
