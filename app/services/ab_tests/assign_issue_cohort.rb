# frozen_string_literal: true

module AbTests
  # Persists randomization once per issue; subsequent runs only inherit membership.
  # @spec PROMPT-EVOLUTION-007
  class AssignIssueCohort
    def self.call(agent_run:)
      new(agent_run).assign
    end

    def self.prompt_version_for(run)
      assignment = assignment_for(run, includes: [ :ab_test, { ab_test_variant: [ :prompt_version, :repair_prompt_version ] } ])
      return unless assignment && !assignment.ab_test.cancelled? && run.goal == "create_pr"
      return if run.synthetic? || run.tdd_governed?

      variant = assignment.ab_test_variant
      version = run.source_pull_request_number.present? || run.issue&.is_pull_request? ? variant.repair_prompt_version : variant.prompt_version
      version if version&.activatable?
    end

    def self.assignment_for(run, includes: nil)
      return unless run

      assignments = run.ab_test_assignments.where.not(ab_test_cohort_id: nil)
      assignments = assignments.includes(*includes) if includes
      assignments.first
    end

    def initialize(run)
      @run = run
    end

    def assign
      return if run.synthetic? || !%w[create_pr review].include?(run.goal)
      return if run.issue && run.issue.project_id != run.project_id

      return unless AbTest.joins(:prompt).where(assignment_unit: "issue", prompts: { project_id: run.project_id })
        .where.not(status: "draft").exists?

      issue = run.issue || existing_cohort&.issue
      return unless issue

      issue.with_lock("FOR NO KEY UPDATE") do
        cohort = existing_cohort || enroll
        return unless cohort

        assignment = AbTestAssignment.find_or_create_by!(ab_test: cohort.ab_test, agent_run: run) do |row|
          row.ab_test_variant = cohort.ab_test_variant
          row.ab_test_cohort = cohort
        end
        version = run.custom_prompt.present? || run.external_execution? ? nil : self.class.prompt_version_for(run)
        # Preserve creation saved_changes for the run’s after_commit scheduling hooks.
        if version
          run.prompt_version = version
          run.update_columns(prompt_version_id: version.id)
        end
        assignment
      end
    end

    private

    attr_reader :run

    def existing_cohort
      return @existing_cohort if defined?(@existing_cohort)

      direct = AbTestCohort.where(issue_id: run.issue_id).order(:id).last if run.issue_id
      return @existing_cohort = direct if direct

      number = run.source_pull_request_number || (run.issue.github_number if run.issue&.is_pull_request?)
      return @existing_cohort = nil unless number

      @existing_cohort = AbTestCohort.joins(ab_test_assignments: :agent_run)
        .where(agent_runs: { project_id: run.project_id, pull_request_number: number }).order(:id).last
    end

    def enroll
      return unless run.goal == "create_pr" && run.issue && !run.issue.is_pull_request? && run.source_pull_request_number.nil?
      return if run.custom_prompt.present? || run.tdd_governed? || run.external_execution?
      return unless run.issue.trusted?
      return if run.project_id != run.issue.project_id
      return if AgentRun.where(issue_id: run.issue_id, goal: "create_pr").where.not(id: run.id).exists?

      experiment = AbTest.running.where(assignment_unit: "issue")
        .joins(:prompt).find_by(prompts: { project_id: run.project_id, slug: "coding.issue_implementation", active: true })
      return unless experiment && experiment.started_at && run.created_at >= experiment.started_at

      # Serialize against cancellation and enrollment in other issues as well as retries.
      experiment.with_lock do
        return unless experiment.running?

        variants = experiment.ab_test_variants.order(:id).to_a
        return if variants.empty?

        variant = Experiments::AssignmentPicker.pick(variants: variants,
          counts: experiment.ab_test_cohorts.group(:ab_test_variant_id).count,
          strategy: :inversely_weighted, random: method(:rand))
        now = Time.current
        experiment.ab_test_cohorts.create!(issue: run.issue, ab_test_variant: variant,
          enrolled_at: now, observation_ends_at: now + experiment.observation_window_days.days)
      end
    end
  end
end
