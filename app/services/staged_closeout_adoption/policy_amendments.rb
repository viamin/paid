# frozen_string_literal: true

module StagedCloseoutAdoption
  # Applies a separately reviewed allowance without replacing the immutable
  # mapping revision or its recorded verification history.
  # @spec STAGED-CLOSEOUT-ADOPTION-021
  class PolicyAmendments
    Preview = Data.define(:eligible, :reason, :retry_state, :admission_identity) do
      def eligible? = eligible

      # Remaining allowance after the generations and failures already spent.
      def summary
        { eligible:, reason:, retry_reason: retry_state&.reason, admission_identity:,
          remaining_attempts: retry_state && (retry_state.max_attempts - spent_attempts),
          remaining_renewals: retry_state && ((retry_state.max_renewals || 0) - retry_state.renewals) }
      end

      private

      def spent_attempts = retry_state.max_renewals.nil? ? retry_state.attempts : retry_state.failure_attempts
    end
    Result = Data.define(:amendment, :preview)
    ProposedPolicy = Data.define(:retry_policy, :execution_path)
    AMENDABLE_FIELDS = %w[max_attempts max_renewals retryable_outcomes].freeze

    def self.preview(...) = new(...).preview
    def self.amend(...) = new(...).amend

    def initialize(mapping:, project:, actor: nil, retry_policy: nil)
      @mapping = mapping
      @project = project
      @actor = actor
      @retry_policy = retry_policy&.stringify_keys
    end

    # Read-only: reports what #amend would apply without recording anything.
    def preview
      authorize!
      evaluate
    end

    def amend
      authorize!

      mapping.with_lock do
        validate_amendment!
        result = evaluate
        raise Error, result.reason unless result.eligible?

        amendment = StagedCloseoutPolicyAmendment.create!(account: project.account, project:, staged_closeout_mapping: mapping,
          reviewed_by: actor, retry_policy: proposed_policy, reviewed_at: Time.current)
        mapping.apply_effective_retry_policy!(proposed_policy)
        Result.new(amendment, result)
      end
    end

    private

    attr_reader :actor, :mapping, :project, :retry_policy

    def evaluate
      return Preview.new(false, "retry_policy_invalid", nil, nil) unless proposed_policy
      return Preview.new(false, "allowance_not_increased", nil, nil) unless increased_allowance?

      eligibility = Mappings.eligible_for(mapping:, project:, issue: mapping.issue)
      return Preview.new(false, eligibility.reason, nil, nil) unless eligibility.eligible?

      Preview.new(true, nil, CloseoutVerifications::RetryPolicy.for(mapping: proposed_mapping,
        run: history.last, history:, repair_ready: false), history_identity)
    end

    def authorize!
      raise Error, "actor is not authorized to manage this project" unless actor && ProjectPolicy.new(actor, project).update?
      raise Error, "mapping does not belong to this project" unless mapping.project_id == project.id
    end

    def validate_policy!
      raise Error, "retry policy must use bounded reviewed allowances" unless proposed_policy
    end

    def validate_amendment!
      validate_policy!
      raise Error, "policy amendment must increase an existing allowance" unless increased_allowance?
    end

    def history
      @history ||= history_scope.order(:closeout_verification_generation, :id).to_a
    end

    def mapping_runs
      AgentRun.where(project:, issue: mapping.issue, closeout_mapping_id: mapping.id,
        goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, synthetic: true)
    end

    # A preview has no pending source PR or merge commit. It therefore counts the latest
    # historical identity and returns that identity to make its scope explicit to reviewers.
    def history_scope
      return live_target_runs if mapping.stage == "live_environment"

      latest = mapping_runs.order(id: :desc).first
      return mapping_runs.none unless latest

      mapping_runs.where(source_pull_request_number: latest.source_pull_request_number, base_commit_sha: latest.base_commit_sha)
    end

    def live_target_runs
      mapping_runs.where(closeout_environment: mapping.environment_class,
        closeout_target_revision: TrustedMeasurements::DeploymentSignal.current.to_s)
    end

    def history_identity
      run = history.last
      return unless run

      if mapping.stage == "live_environment"
        { environment_class: run.closeout_environment, target_revision: run.closeout_target_revision }
      else
        { source_pull_request_number: run.source_pull_request_number, base_commit_sha: run.base_commit_sha }
      end
    end

    def proposed_mapping
      ProposedPolicy.new(proposed_policy, mapping.execution_path)
    end

    def increased_allowance?
      return false unless proposed_policy

      proposed_limit >= current_limit && proposed_renewals >= current_renewals &&
        (proposed_limit > current_limit || proposed_renewals > current_renewals)
    end

    def proposed_policy
      return @proposed_policy if defined?(@proposed_policy)
      return @proposed_policy = nil unless retry_policy.is_a?(Hash)

      policy = current_policy.merge(retry_policy.slice(*AMENDABLE_FIELDS))
      policy["retryable_outcomes"] ||= CloseoutVerifications::RetryPolicy::RETRYABLE_OUTCOMES
      @proposed_policy = policy if CloseoutVerifications::RetryPolicy.valid?(policy)
    end

    def current_policy = mapping.effective_retry_policy.to_h.stringify_keys
    def current_limit = CloseoutVerifications::RetryPolicy.limit(current_policy).to_i
    def current_renewals = current_policy.fetch("max_renewals", 0).to_i
    def proposed_limit = CloseoutVerifications::RetryPolicy.limit(proposed_policy).to_i
    def proposed_renewals = proposed_policy.fetch("max_renewals", 0).to_i
  end
end
