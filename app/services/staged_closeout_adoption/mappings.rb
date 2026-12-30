# frozen_string_literal: true

require "digest"
require "timeout"

module StagedCloseoutAdoption
  class Mappings
    Result = Data.define(:mapping, :reason) do
      def eligible? = reason.nil?
    end

    TARGET_OBSERVATION_LIFETIME = 30
    UNOBSERVED_TARGET = Object.new.freeze
    TargetObservation = Data.define(:scope, :target, :observed_at)
    OBSERVATION_SCOPE = %w[id account_id project_id issue_id revision criterion_key criterion_digest
      stage execution_path target_key target_version target_digest environment_class].freeze
    private_constant :TargetObservation, :UNOBSERVED_TARGET, :OBSERVATION_SCOPE

    STAGE_PHASES = {
      "pre_merge" => [ Automation::Phases::CODING ],
      "merged_revision" => [ Automation::Phases::RELEASE_DEPLOYMENT ],
      "live_environment" => [ Automation::Phases::RELEASE_DEPLOYMENT, Automation::Phases::OPERATIONS ]
    }.freeze
    TARGET_SHAPES = {
      "pre_merge" => "source_pr_head",
      "merged_revision" => "source_pr_merged_revision",
      "live_environment" => "live_signal"
    }.freeze
    REQUIRED_ATTRIBUTES = %w[criterion_key stage phase target_shape execution_path target_key freshness_seconds].freeze

    def self.approve(...) = new(...).approve
    def self.approve_batch(project:, actor:, issue:, attributes:)
      new(project:, actor:, issue:).approve_batch(attributes)
    end
    def self.revoke(mapping:, project:, actor:, issue:, attributes:)
      new(project:, actor:, issue:, attributes:).revoke(mapping)
    end
    def self.target_current?(mapping:, project:, target_observation: UNOBSERVED_TARGET)
      new(project:).target_current?(mapping, target_observation:)
    end

    def self.observe_target(mapping:, project:)
      new(project:).observe_target(mapping)
    end

    def self.eligible_for(mapping:, project:, issue:, observed_merge: false, observed_target: nil, target_observation: UNOBSERVED_TARGET)
      new(project:, issue:).eligible_for(mapping, observed_merge:, observed_target:, target_observation:)
    end

    def self.eligible_scope_for(mapping:, project:, issue:, observed_merge: false, observed_target: nil)
      new(project:, issue:).eligible_scope_for(mapping, observed_merge:, observed_target:)
    end

    def initialize(project:, actor: nil, issue: nil, attributes: {})
      @project = project
      @actor = actor
      @issue = issue
      @attributes = attributes.stringify_keys
    end

    # @spec STAGED-CLOSEOUT-ADOPTION-002 STAGED-CLOSEOUT-ADOPTION-003 STAGED-CLOSEOUT-ADOPTION-018
    def approve
      approve_batch([ attributes ]).sole
    end

    # Validate the whole review before its own supersessions change evidence.
    # @spec STAGED-CLOSEOUT-ADOPTION-020
    def approve_batch(entries)
      original_attributes = @attributes
      authorize!
      raise Error, "issue does not belong to this project" unless issue.project_id == project.id
      unless entries.is_a?(Array) && entries.any? && entries.all? { |entry| entry.is_a?(Hash) }
        raise Error, "mappings must be a nonempty array of reviewed entries"
      end

      project.with_lock do
        @assessment = nil
        @enrollment = nil
        raise Error, "staged closeout adoption is disabled" unless enrollment.enabled?

        reviewed = entries.map do |entry|
          @attributes = entry.stringify_keys
          mapping_attributes(validate_approval!, next_revision)
        end
        keys = reviewed.map { |values| values.fetch(:criterion_key) }
        raise Error, "duplicate mapping criteria" unless keys.uniq.size == keys.size

        reviewed.map { |values| persist_approval!(values) }
      end
    ensure
      @attributes = original_attributes
    end

    # @spec STAGED-CLOSEOUT-ADOPTION-002 STAGED-CLOSEOUT-ADOPTION-004
    def revoke(mapping)
      authorize!
      raise Error, "mapping does not belong to this project" unless mapping.project_id == project.id

      mapping.with_lock do
        return mapping unless mapping.current?

        mapping.update!(status: "revoked", invalidated_by: actor, invalidated_at: Time.current, invalidation_reason: "revoked_by_reviewer")
      end
      mapping
    end

    # Rechecks reviewed scope and authority at admission and claim boundaries;
    # the reason remains inspectable on operator surfaces.
    # @spec STAGED-CLOSEOUT-ADOPTION-004 STAGED-CLOSEOUT-ADOPTION-007 STAGED-CLOSEOUT-ADOPTION-016
    def eligible_for(mapping, observed_merge: false, observed_target: nil, target_observation: UNOBSERVED_TARGET)
      scope = eligible_scope_for(mapping, observed_merge:, observed_target:)
      return scope unless scope.eligible?

      if mapping.execution_path == "hosted_ci" && target_observation.is_a?(TargetObservation) && !observation_fresh?(target_observation)
        return Result.new(mapping, "hosted_target_observation_expired")
      end
      return Result.new(mapping, "target_changed_or_unavailable") unless target_matches?(mapping, target_observation:)

      Result.new(mapping, nil)
    rescue Error => error
      Result.new(mapping, error.message)
    end

    # Local authority only; this result never substitutes for target validation
    # when admitting or claiming a generation.
    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-002
    def eligible_scope_for(mapping, observed_merge: false, observed_target: nil)
      return Result.new(mapping, "mapping_scope_mismatch") unless mapping.project_id == project.id &&
        mapping.account_id == project.account_id && issue&.project_id == project.id && mapping.issue_id == issue.id &&
        mapping.staged_closeout_enrollment_id == enrollment.id
      enabled = (observed_merge || observed_target) ? current_enrollment_enabled? : enrollment.enabled?
      return Result.new(mapping, "project_not_enrolled") unless enabled
      return Result.new(mapping, "mapping_not_current") unless mapping.current?
      source_state = Issue.where(id: issue.id, project_id: project.id).pick(:github_state, :paused)
      return Result.new(mapping, "source_issue_closed") unless source_state&.first == "open"
      return Result.new(mapping, "source_issue_paused") if source_state.last
      return Result.new(mapping, "retry_policy_invalid") unless CloseoutVerifications::RetryPolicy.valid?(mapping.effective_retry_policy)
      observed_stage = observed_target || ("merged_revision" if observed_merge)
      observed_stage = nil unless %w[merged_revision live_environment].include?(observed_stage) && mapping.stage == observed_stage
      current_criteria = if mapping.execution_path == "hosted_ci" && observed_stage
        persisted_admission_criteria
      else
        admission_criteria(observed_target: observed_stage)
      end
      return Result.new(mapping, "criterion_not_current") unless current_criteria.include?(mapping.criterion_key)
      return Result.new(mapping, "criterion_changed") unless criterion_digest(mapping.criterion_key) == mapping.criterion_digest
      return Result.new(mapping, "phase_policy_disabled") unless Automation::EffectivePolicy.call(
        project:, phase: mapping.phase, work_item: issue, trigger: :automatic
      ).permitted?
      Result.new(mapping, nil)
    rescue Error => error
      Result.new(mapping, error.message)
    end

    # Revalidates a reviewed target without consulting the acceptance assessment,
    # whose source revision itself includes verification evidence.
    # @spec PARTIAL-CLOSEOUT-057
    def target_current?(mapping, target_observation: UNOBSERVED_TARGET)
      mapping.project_id == project.id && target_matches?(mapping, target_observation:)
    rescue Error => error
      Rails.logger.info(message: "staged_closeout.target_unavailable", mapping_id: mapping.id, reason: error.message)
      false
    end

    # The only constructor reads provider authority before the caller takes a
    # verification lock. This transient value cannot be restored from metadata.
    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-007 HOSTED-CI-EVIDENCE-011
    def observe_target(mapping)
      unless mapping.project_id == project.id && mapping.account_id == project.account_id && mapping.execution_path == "hosted_ci"
        raise Error, "mapping_scope_mismatch"
      end

      observed_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      target = Timeout.timeout(TARGET_OBSERVATION_LIFETIME) { resolve_target_for(mapping) }
      TargetObservation.new(immutable_identity(mapping.attributes.slice(*OBSERVATION_SCOPE)),
        immutable_identity(target), observed_at)
    rescue Timeout::Error
      raise Error, "hosted_target_observation_timeout"
    end

    private

    attr_reader :actor, :attributes, :issue, :project

    def validate_approval!
      validate_required_attributes!
      unless CloseoutVerifications::RetryPolicy.limit(retry_policy)
        raise Error, "retry policy must permit between one and three total attempts"
      end
      unless CloseoutVerifications::RetryPolicy.valid?(retry_policy)
        raise Error, "retry policy must use bounded reviewed allowances"
      end
      validate_criterion!
      validate_stage!
      validate_evidence_validity!
      resolve_target!
    end

    def enrollment
      @enrollment ||= project.staged_closeout_enrollment || project.build_staged_closeout_enrollment(account: project.account)
    end

    # Observed targets re-read authority at admission and execution claim.
    def current_enrollment_enabled?
      StagedCloseoutEnrollment.uncached do
        StagedCloseoutEnrollment.where(id: enrollment.id, project_id: project.id, enabled: true).exists?
      end
    end

    def authorize!
      raise Error, "actor is not authorized to manage this project" unless actor && ProjectPolicy.new(actor, project).update?
    end

    def validate_criterion!
      raise Error, "criterion is not current for this issue" unless criteria.include?(criterion_key)
    end

    def validate_required_attributes!
      missing = REQUIRED_ATTRIBUTES.reject { |key| attributes.key?(key) }
      raise Error, "missing required mapping attributes: #{missing.join(", ")}" if missing.any?
    end

    def criteria
      raise Error, "closeout assessment is stale" if assessment.stale?

      assessed_criterion_keys
    end

    # A newly observed target changes delivery evidence, not approved intent.
    # It may schedule a reviewed check but cannot satisfy acceptance itself.
    # @spec STAGED-CLOSEOUT-ADOPTION-010
    def admission_criteria(observed_target:)
      return criteria unless observed_target
      unless assessment.intent_revision == PartialCloseouts::Assessment.intent_revision_for(issue)
        raise Error, "closeout assessment is stale"
      end

      assessed_criterion_keys
    end

    # Historical omissions stay visible as unknown, but cannot authorize a
    # new mapping or execution until the actual report assesses them again.
    # @spec STAGED-CLOSEOUT-ADOPTION-003 STAGED-CLOSEOUT-ADOPTION-004
    def assessed_criterion_keys
      criteria = assessment.assessment["criteria"]
      return [] unless criteria.is_a?(Array)

      criteria.filter_map do |criterion|
        key = criterion["criterion"] if criterion.is_a?(Hash)
        key if key.is_a?(String) && key.present?
      end
    end

    # Observed hosted work requires current intent, not a recursively rebuilt
    # evidence packet. Match Assessment's latest assessment/failure selection.
    def persisted_admission_criteria
      reconciliation = issue.agent_runs.where("reconciliation ? 'assessment' OR reconciliation ? 'acceptance_audit_failure'")
        .order(id: :desc).pick(:reconciliation)
      payload = reconciliation.to_h["assessment"]
      unless payload.is_a?(Hash) && payload["intent_revision"] == PartialCloseouts::Assessment.intent_revision_for(issue)
        raise Error, "closeout assessment is stale"
      end

      Array(payload["criteria"]).filter_map { |criterion| criterion["criterion"] if criterion.is_a?(Hash) }
    end

    def assessment
      @assessment ||= PartialCloseouts::Assessment.call(issue)
    end

    def criterion_key
      attributes.fetch("criterion_key")
    end

    # An omitted policy is a reviewed proposal, while an explicit empty policy
    # retains the stricter legacy one-shot choice.
    # @spec STAGED-CLOSEOUT-ADOPTION-021
    def retry_policy
      return attributes.fetch("retry_policy") if attributes.key?("retry_policy")

      return {} unless attributes["execution_path"] == "technical_prerequisite"

      CloseoutVerifications::RetryPolicy.default_policy
    end

    def criterion_digest(key = criterion_key)
      StagedCloseoutMapping.digest_for(issue:, criterion_key: key)
    end

    def validate_stage!
      stage = attributes.fetch("stage")
      phase = attributes.fetch("phase")
      raise Error, "stage and phase do not match" unless STAGE_PHASES.fetch(stage, []).include?(phase)
      raise Error, "stage and target do not match" unless TARGET_SHAPES[stage] == attributes.fetch("target_shape")
      raise Error, "live environment mappings require an environment class" if stage == "live_environment" && attributes["environment_class"].blank?
      if attributes.fetch("execution_path") == "trusted_measurement" && stage != "live_environment"
        raise Error, "trusted measurements require a live environment target"
      end
      if attributes.fetch("execution_path") == "hosted_ci" && stage != "merged_revision"
        raise Error, "hosted checks require a merged-revision target"
      end
    end

    def validate_evidence_validity!
      return unless CloseoutVerifications::RetryPolicy.validity(attributes.fetch("retry_policy", {})) == "version_bound"
      unless attributes.fetch("stage") == "merged_revision" && attributes.fetch("execution_path") == "technical_prerequisite"
        raise Error, "version-bound evidence requires a merged revision technical prerequisite"
      end
      raise Error, "version-bound evidence requires a reviewed environment identity" if attributes["environment_class"].blank?
    end

    def resolve_target!
      case attributes.fetch("execution_path")
      when "technical_prerequisite"
        requirement = PreCommitRequirement.resolve(project:, user: actor).find { |candidate| candidate.id == attributes.fetch("target_key").to_i }
        raise Error, "recipe is unavailable or unauthorized" unless requirement && !requirement.user_level?
        if attributes["stage"] == "pre_merge" && !requirement.run_before_commit?
          raise Error, "pre-merge recipes must run before commits"
        end
        { key: requirement.id.to_s, version: requirement.updated_at.utc.iso8601, digest: native_recipe_digest(requirement) }
      when "trusted_measurement"
        key = attributes.fetch("target_key")
        check = TrustedMeasurements.check_class(key)
        { key:, version: check.version.to_s, digest: TrustedMeasurements.implementation_digest(key) }
      when "hosted_ci"
        resolve_hosted_target!
      else
        raise Error, "execution path is not permitted"
      end
    rescue TrustedMeasurements::UnknownCheckError
      raise Error, "check is unavailable or unauthorized"
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-007
    def resolve_hosted_target!
      raise Error, "hosted checks require a merged-revision target" unless attributes["stage"] == "merged_revision"
      raise Error, "hosted workflow file is required" if attributes["target_key"].blank?

      CloseoutVerifications::HostedCiContract.resolve(client: project.client,
        repository: project.full_name, workflow_path: attributes.fetch("target_key"), source_sha: hosted_source_sha!)
    rescue GithubClient::AuthenticationError
      raise Error, "hosted workflow unavailable: GitHub authentication is required"
    rescue GithubClient::RateLimitError
      raise Error, "hosted workflow unavailable: GitHub rate limit must reset"
    rescue CloseoutVerifications::HostedCiContract::Error => error
      reason = case error.message
      when "hosted_proof_reload_required"
        "refresh the development services to load the reviewed verifier, then retry"
      when "hosted_workflow_path_invalid"
        "choose a workflow file under .github/workflows"
      else
        "current workflow identity could not be verified"
      end
      raise Error, "hosted workflow unavailable: #{reason}"
    rescue GithubClient::Error
      raise Error, "hosted workflow unavailable: current workflow identity could not be verified"
    end

    def hosted_source_sha!
      delivery = Issues::CloseoutEvidence.call(issue).merged_prs.last
      source = project.issues.pull_requests_only.find_by(github_number: delivery&.number,
        github_state: "closed", pr_review_phase: "merged")
      unless source&.merged_commit_sha&.match?(/\A[0-9a-f]{40}\z/) && source.last_scanned_head_sha&.match?(/\A[0-9a-f]{40}\z/)
        raise Error, "hosted workflow unavailable: delivered source identity could not be verified"
      end

      source.last_scanned_head_sha
    end

    # @spec PARTIAL-CLOSEOUT-059
    def native_recipe_digest(requirement)
      identity = [ requirement.id, requirement.command, requirement.check_type ]
      if requirement.native_timeout_seconds != PreCommitRequirement::DEFAULT_NATIVE_TIMEOUT_SECONDS
        identity.concat([ "native_timeout_seconds", requirement.native_timeout_seconds ])
      end
      Digest::SHA256.hexdigest(identity.join("\0"))
    end

    def mapping_attributes(target, revision)
      {
        account: project.account, project:, issue:, staged_closeout_enrollment: enrollment, reviewed_by: actor,
        criterion_key:, criterion_digest:, stage: attributes.fetch("stage"), phase: attributes.fetch("phase"),
        target_shape: attributes.fetch("target_shape"), execution_path: attributes.fetch("execution_path"),
        target_key: target[:key], target_version: target[:version], target_digest: target[:digest],
        environment_class: attributes["execution_path"] == "hosted_ci" ? "github_actions" : attributes["environment_class"],
        freshness_seconds: attributes.fetch("freshness_seconds"),
        retry_policy:, revision:, reviewed_at: Time.current
      }
    end

    def persist_approval!(values)
      project.staged_closeout_mappings.where(issue:, criterion_key: values.fetch(:criterion_key)).approved.update_all(
        status: "superseded", invalidated_by_id: actor.id, invalidated_at: Time.current, invalidation_reason: "replaced_by_review"
      )
      StagedCloseoutMapping.create!(values)
    end

    def next_revision
      project.staged_closeout_mappings.where(issue:, criterion_key:).maximum(:revision).to_i + 1
    end

    def target_matches?(mapping, target_observation: UNOBSERVED_TARGET)
      if mapping.execution_path == "hosted_ci" && !target_observation.equal?(UNOBSERVED_TARGET)
        return observation_matches?(mapping, target_observation)
      end

      fresh = resolve_target_for(mapping)
      fresh[:version] == mapping.target_version && fresh[:digest] == mapping.target_digest
    end

    def observation_matches?(mapping, observation)
      return false unless observation.is_a?(TargetObservation)

      observation_fresh?(observation) && observation.scope == mapping.attributes.slice(*OBSERVATION_SCOPE) &&
        observation.target == { key: mapping.target_key, version: mapping.target_version, digest: mapping.target_digest }
    end

    def observation_fresh?(observation)
      age = Process.clock_gettime(Process::CLOCK_MONOTONIC) - observation.observed_at
      age >= 0 && age < TARGET_OBSERVATION_LIFETIME
    end

    def immutable_identity(values)
      values.transform_values { |value| value.is_a?(String) ? value.dup.freeze : value }.freeze
    end

    def resolve_target_for(mapping)
      original_attributes = @attributes
      original_issue = @issue
      @issue ||= mapping.issue
      @attributes = { "execution_path" => mapping.execution_path, "target_key" => mapping.target_key, "stage" => mapping.stage }
      resolve_target!
    ensure
      @attributes = original_attributes
      @issue = original_issue
    end
  end
end
