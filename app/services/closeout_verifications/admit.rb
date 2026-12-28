# frozen_string_literal: true

module CloseoutVerifications
  # Admits immutable merge-bound verification work for the main scheduler.
  # @spec STAGED-CLOSEOUT-ADOPTION-009 STAGED-CLOSEOUT-ADOPTION-010
  class Admit
    IDENTITY_INDEX = "index_agent_runs_closeout_verification_attempt_identity".freeze

    Outcome = Data.define(:runs, :reason) do
      def admitted? = runs.any?
    end

    def self.call(...) = new(...).call

    def initialize(source_pr:, merge_commit_sha:, mapping_ids: nil)
      @source_pr = source_pr
      @merge_commit_sha = merge_commit_sha.to_s
      @mapping_ids = mapping_ids
    end

    def call
      return Outcome.new([], "source_lineage_missing") unless source_pr&.is_pull_request? && source_issue
      return Outcome.new([], "merge_revision_missing") if merge_commit_sha.blank?
      return Outcome.new([], "project_inactive") unless Project.active.where(id: project.id).exists?
      return Outcome.new([], "project_paused") if paused?

      mapping_results = merged_revision_mappings.map { |mapping| eligible(mapping) }
      return Outcome.new([], no_mapping_reason(mapping_results)) if mapping_results.empty? || mapping_results.none?(&:eligible?)

      runs = mapping_results.filter_map { |result| admit(result.mapping) if result.eligible? }
      Outcome.new(runs, runs.empty? ? (@existing_reason || "already_current_result") : nil)
    end

    private

    attr_reader :mapping_ids, :merge_commit_sha, :source_pr

    def project = source_pr.project

    def source_issue
      @source_issue ||= source_pr.parent_issue || source_evidence_run&.issue
    end

    def source_evidence_run
      @source_evidence_run ||= PartialCloseouts::Assessment.latest_source_pull_request_evidence_run_for(
        project:, pull_request_number: source_pr.github_number
      )
    end

    def paused?
      project.paused? || project.scheduler_paused? || project.quality_paused? || project.account.scheduler_paused?
    end

    # @spec STAGED-CLOSEOUT-ADOPTION-015
    def merged_revision_mappings
      mappings = project.staged_closeout_mappings.where(issue: source_issue).approved.where(stage: "merged_revision").includes(:policy_amendments)
      mappings = mappings.where(id: mapping_ids) unless mapping_ids.nil?
      mappings.order(:id)
    end

    def eligible(mapping)
      StagedCloseoutAdoption::Mappings.eligible_for(mapping:, project:, issue: source_issue, observed_merge: true)
    end

    def no_mapping_reason(results)
      if results.empty?
        return "live_target_unconfirmed" if live_environment_mapping?

        return "no_merged_revision_mapping"
      end

      results.map(&:reason).compact.first || "no_eligible_mapping"
    end

    def live_environment_mapping?
      project.staged_closeout_mappings.where(issue: source_issue).approved.where(stage: "live_environment").exists?
    end

    def admit(mapping)
      history = identity_scope(mapping).order(:closeout_verification_generation).to_a
      existing = existing_run(mapping, history:)
      retry_state = RetryPolicy.for(mapping:, run: existing, history:)
      recovery_check = repair_check(existing) if retry_state.reason == "failure_repair_required" &&
        mapping.execution_path == "technical_prerequisite"
      retry_state = RetryPolicy.for(mapping:, run: existing, history:, repair_ready: true) if recovery_check
      unless retry_state.generation
        @existing_reason = case retry_state.reason
        when "verification_in_progress" then "already_admitted"
        when "result_current" then "already_current_result"
        else retry_state.reason
        end
        return
      end

      persist_admission(mapping, retry_state.generation, recovery_check:)
    rescue ActiveRecord::RecordNotUnique => error
      raise error unless identity_collision?(error)

      @existing_reason ||= "already_admitted"
      nil
    end

    # The run row and its GoodJob row commit together: an enqueue failure
    # rolls the admission back instead of stranding a queued identity that
    # every later observation would refuse to re-enqueue.
    def persist_admission(mapping, generation, recovery_check: nil)
      AgentRun.transaction do
        attributes = run_attributes(mapping).merge(closeout_verification_generation: generation)
        if recovery_check
          attributes[:external_metadata] = attributes.fetch(:external_metadata).merge("closeout_recovery" => recovery_check)
        end
        run = AgentRun.create!(attributes)
        ProcessRunQueueJob.perform_later
        run
      end
    end

    # Uses the same rollout/placement inspection as execution. This is a
    # prerequisite recheck, never a capacity reservation or new authorization.
    def repair_check(run)
      inspection = TechnicalPrerequisites::CapabilityInspection.call(agent_run: run,
        performance_recipe: run.external_metadata.dig(TechnicalPrerequisites::RECIPE_KEY, "performance_measurement"))
      return unless inspection.runnable?

      { "from_run_id" => run.id, "checked_at" => Time.current.utc.iso8601(6),
        "capability" => "runnable", "host" => inspection.host }
    end

    # Only the admission identity's unique index converges to the winning
    # admission; a violation of any other constraint is a bug and surfaces.
    def identity_collision?(error)
      error.message.include?(IDENTITY_INDEX)
    end

    def existing_run(mapping, history: nil)
      run = history&.last || identity_scope(mapping).order(closeout_verification_generation: :desc).first
      return unless run

      ProcessRunQueueJob.perform_later if run.status == "queued"
      @existing_reason = run.status == "completed" ? "already_current_result" : "already_admitted"
      run
    end

    def identity_scope(mapping)
      AgentRun.where(project:, issue: source_issue, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL,
        source_pull_request_number: source_pr.github_number, base_commit_sha: merge_commit_sha,
        closeout_mapping_id: mapping.id)
    end

    def run_attributes(mapping)
      {
        project:, issue: source_issue, agent_type: "internal_agent", goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL,
        status: "queued", trigger_type: "automatic", synthetic: true,
        branch_name: "closeout-verification-#{SecureRandom.hex(6)}",
        source_pull_request_number: source_pr.github_number, base_commit_sha: merge_commit_sha,
        closeout_mapping_id: mapping.id, closeout_criterion_key: mapping.criterion_key,
        closeout_recipe_version: mapping.target_version, closeout_recipe_digest: mapping.target_digest,
        external_metadata: { "closeout_verification" => {
          "stage" => mapping.stage, "mapping_revision" => mapping.revision,
          "source_pr_number" => source_pr.github_number, "merged_commit_sha" => merge_commit_sha
        } }
      }
    end
  end
end
