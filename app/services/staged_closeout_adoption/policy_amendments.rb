# frozen_string_literal: true

module StagedCloseoutAdoption
  # Applies a separately reviewed allowance without replacing the immutable
  # mapping revision or its recorded verification history.
  # @spec STAGED-CLOSEOUT-ADOPTION-021
  class PolicyAmendments
    Preview = Data.define(:eligible, :reason, :retry_state) do
      def eligible? = eligible
    end

    def self.preview(...) = new(...).preview
    def self.amend(...) = new(...).amend

    def initialize(mapping:, project:, actor: nil, retry_policy: nil)
      @mapping = mapping
      @project = project
      @actor = actor
      @retry_policy = retry_policy&.stringify_keys
    end

    def preview
      return Preview.new(false, "retry_policy_invalid", nil) unless CloseoutVerifications::RetryPolicy.valid?(retry_policy)

      eligibility = Mappings.eligible_for(mapping:, project:, issue: mapping.issue)
      return Preview.new(false, eligibility.reason, nil) unless eligibility.eligible?

      Preview.new(true, nil, CloseoutVerifications::RetryPolicy.for(mapping: proposed_mapping,
        run: history.last, history:, repair_ready: false))
    end

    def amend
      authorize!
      raise Error, "policy amendment must increase an existing allowance" unless increased_allowance?

      mapping.with_lock do
        result = preview
        raise Error, result.reason unless result.eligible?

        StagedCloseoutPolicyAmendment.create!(account: project.account, project:, staged_closeout_mapping: mapping,
          reviewed_by: actor, retry_policy:, reviewed_at: Time.current)
      end
    end

    private

    attr_reader :actor, :mapping, :project, :retry_policy

    def authorize!
      raise Error, "actor is not authorized to manage this project" unless actor && ProjectPolicy.new(actor, project).update?
      raise Error, "mapping does not belong to this project" unless mapping.project_id == project.id
    end

    def history
      @history ||= AgentRun.where(project:, issue: mapping.issue, closeout_mapping_id: mapping.id,
        goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, synthetic: true).order(:closeout_verification_generation).to_a
    end

    def proposed_mapping
      Data.define(:retry_policy, :execution_path).new(retry_policy, mapping.execution_path)
    end

    def increased_allowance?
      current = mapping.effective_retry_policy
      CloseoutVerifications::RetryPolicy.limit(retry_policy) >= CloseoutVerifications::RetryPolicy.limit(current) &&
        retry_policy.fetch("max_renewals", 0).to_i >= current.fetch("max_renewals", 0).to_i
    end
  end
end
