# frozen_string_literal: true

module CloseoutVerifications
  # Rechecks the authority bound when a merged-revision verification was admitted.
  # @spec NATIVE-CLOSEOUT-VALIDATION-002 PARTIAL-CLOSEOUT-057 HOSTED-CI-EVIDENCE-001
  # @spec HOSTED-CI-EVIDENCE-007 HOSTED-CI-EVIDENCE-011
  class Admission
    Result = Data.define(:mapping, :reason, :terminal) do
      def admitted? = mapping.present?
      def terminal? = terminal
    end

    def self.call(...) = new(...).call

    # @spec STAGED-CLOSEOUT-ADOPTION-016
    def self.paused?(agent_run:)
      project = agent_run.project
      project.paused? || project.scheduler_paused? || project.quality_paused? || project.account.scheduler_paused? ||
        Issue.where(id: agent_run.issue_id, project_id: project.id, paused: true).exists?
    end

    def self.budget(agent_run:) = CostBudgets::Check.call(agent_run.project, agent_run:)

    def initialize(agent_run:, target_observation: nil, target_error: nil)
      @agent_run = agent_run
      @target_observation = target_observation
      @target_error = target_error
    end

    def call
      return stale("run is not an admitted closeout verification") unless agent_run.native_closeout_verification?

      mapping = StagedCloseoutMapping.find_by(id: agent_run.closeout_mapping_id)
      return stale("reviewed mapping is unavailable") unless mapping && pinned_mapping?(mapping)
      return stale("merged target changed or is unavailable") unless merged_target?(mapping)
      return deferred("project authority is paused") if Admission.paused?(agent_run:)
      return stale("automatic release policy is no longer permitted") unless policy_permitted?(mapping)
      budget = Admission.budget(agent_run:)
      return deferred("budget is unavailable: #{budget[:reason]}") unless budget[:allowed]
      return deferred(target_error) if mapping.execution_path == "hosted_ci" && target_error

      eligibility = eligibility(mapping)
      return eligibility_result(eligibility) unless eligibility.eligible?

      Result.new(mapping, nil, false)
    end

    private

    attr_reader :agent_run, :target_observation, :target_error

    def stale(reason) = Result.new(nil, reason, true)
    def deferred(reason) = Result.new(nil, reason, false)

    def pinned_mapping?(mapping)
      mapping.issue_id == agent_run.issue_id && mapping.stage == "merged_revision" &&
        mapping.execution_path.in?(%w[technical_prerequisite hosted_ci]) &&
        (mapping.execution_path != "hosted_ci" || hosted_request_valid?) &&
        mapping.criterion_key == agent_run.closeout_criterion_key &&
        mapping.target_version == agent_run.closeout_recipe_version &&
        mapping.target_digest == agent_run.closeout_recipe_digest
    end

    def merged_target?(mapping)
      source_pr = agent_run.project.issues.find_by(github_number: agent_run.source_pull_request_number, is_pull_request: true)
      source_pr&.merged_commit_sha == agent_run.base_commit_sha && mapping.issue_id == agent_run.issue_id
    end

    def policy_permitted?(mapping)
      Automation::EffectivePolicy.call(project: agent_run.project, phase: mapping.phase,
        work_item: agent_run.issue, trigger: :automatic).permitted?
    end

    def eligibility(mapping)
      options = mapping.execution_path == "hosted_ci" ? { target_observation: } : {}
      StagedCloseoutAdoption::Mappings.eligible_for(mapping:, project: agent_run.project, issue: agent_run.issue,
        observed_merge: true, **options)
    end

    def eligibility_result(eligibility)
      reason = "reviewed mapping is stale: #{eligibility.reason}"
      [ "closeout assessment is stale", "hosted_target_observation_expired" ].include?(eligibility.reason) ? deferred(reason) : stale(reason)
    end

    def hosted_request_valid?
      request = agent_run.external_metadata.dig("closeout_verification", "hosted_ci")
      request.is_a?(Hash) && request.keys.sort == %w[attempt base_ref expected_head_sha run_id] &&
        %w[run_id attempt].all? { |key| request[key].is_a?(Integer) && request[key].positive? } &&
        request["expected_head_sha"].is_a?(String) && request["expected_head_sha"].match?(/\A[0-9a-f]{40}\z/) &&
        request["expected_head_sha"] == agent_run.expected_remote_head_sha &&
        request["base_ref"].is_a?(String) && request["base_ref"].bytesize.between?(1, 255) &&
        agent_run.closeout_environment == "github_actions"
    end
  end
end
