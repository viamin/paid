# frozen_string_literal: true

require "digest"

module Inbox
  # Resolves a finding only from targeted, current, successful acceptance evidence.
  # @spec LAYERED-VERIFY-033 OPERATOR-INBOX-029
  class ResolveVerifiedLayeredVerificationFinding
    class StaleRevisionError < StandardError; end
    class InvalidEvidenceError < StandardError; end

    def self.call(...) = new(...).call

    def initialize(finding:, user:, code_revision:, source_revision:, check_result_ids:, reason:)
      @finding = finding
      @user = user
      @code_revision = code_revision.to_s
      @source_revision = source_revision.to_s
      @check_result_ids = Array(check_result_ids).flat_map { |ids| ids.to_s.split(/[,[[:space:]]]+/) }
        .filter_map { |id| Integer(id, 10, exception: false) }.uniq
      @reason = reason.to_s
    end

    def call
      validate_inputs!
      finding.with_lock do
        validate_actionable_finding!
        validate_current_scope!
        results = targeted_results
        validate_results!(results)
        validate_new_results!(results)
        finding.update!(status: "resolved", decision: decision_with_appended_resolution)
      end
      finding
    end

    private

    attr_reader :check_result_ids, :code_revision, :finding, :reason, :source_revision, :user

    def validate_inputs!
      raise ArgumentError, "resolution rationale is required" if reason.blank?
      raise ArgumentError, "select targeted acceptance evidence" if check_result_ids.empty?
    end

    def validate_actionable_finding!
      return if finding.status.in?(%w[open deferred])

      raise InvalidEvidenceError, "The verification finding is not open for resolution."
    end

    def validate_current_scope!
      raise StaleRevisionError, "The code revision changed; review fresh acceptance evidence before resolving." unless code_revision == current_project_revision
      raise StaleRevisionError, "The obligation source changed; review fresh evidence before resolving." unless source_revision == obligation.external_revision.to_s
      return if canonical_source_unchanged?

      raise StaleRevisionError, "The obligation source changed; review fresh evidence before resolving."
    rescue GithubClient::Error, Faraday::Error
      raise StaleRevisionError, "The obligation source could not be verified; try again before resolving."
    end

    def targeted_results
      results = LayeredVerificationCheckResult.where(id: check_result_ids, obligation: obligation).order(:id).to_a
      raise InvalidEvidenceError, "Targeted acceptance evidence does not match this finding." unless results.map(&:id).sort == check_result_ids.sort

      results
    end

    def validate_results!(results)
      validate_discrepancy_targets!(results)
      return if results.all? { |result| successful_current_result?(result) }

      raise InvalidEvidenceError, "Targeted acceptance evidence must be completed, supported, and bound to the current code and source revisions."
    end

    def validate_discrepancy_targets!(results)
      selected_targets = results.map { |result| result_target(result) }.uniq
      return if selected_targets.size == discrepancy_targets.size && (selected_targets - discrepancy_targets).empty?

      raise InvalidEvidenceError, "Targeted acceptance evidence must match every check that recorded the latest discrepancy."
    end

    def discrepancy_targets
      result_ids = latest_observation&.fetch("check_result_ids", []) || []
      @discrepancy_targets ||= LayeredVerificationCheckResult
        .where(id: result_ids, obligation: obligation)
        .map { |result| result_target(result) }.uniq
    end

    def result_target(result)
      [ result.correspondence_claim_id, result.producer, result.agent_reported["selected_check"].to_s ]
    end

    def successful_current_result?(result)
      revisions = result.input_revision.stringify_keys
      result.execution_state == "completed" && result.obligation_coverage == "supported" &&
        revisions["code"].to_s == code_revision && revisions["external_revision"].to_s == source_revision
    end

    def validate_new_results!(results)
      return if latest_observation_at && results.none? { |result| used_result_ids.include?(result.id) } &&
        results.all? { |result| result.created_at > latest_observation_at }

      raise InvalidEvidenceError, "Targeted acceptance evidence must be newer than the latest finding observation and unused by an earlier resolution."
    end

    def used_result_ids
      @used_result_ids ||= prior_resolutions.flat_map { |resolution| Array(resolution["check_result_ids"]) }.map(&:to_i)
    end

    def latest_observation_at
      Time.zone.parse(latest_observation&.fetch("recorded_at", "").to_s)
    end

    def latest_observation
      @latest_observation ||= finding.observations.max_by do |observation|
        Time.zone.parse(observation["recorded_at"].to_s)
      end
    end

    def canonical_source_unchanged?
      expected = obligation.external_revision.to_s
      return source_at(expected) == source_at(code_revision) if git_revision?(expected)

      Digest::SHA256.hexdigest(source_at(code_revision)) == expected
    end

    def current_project_revision
      @current_project_revision ||= project.client.ref(project.full_name, "heads/#{project.default_branch}").object.sha.to_s
    end

    def source_at(revision)
      path = obligation.canonical_source_path.presence ||
        raise(StaleRevisionError, "The obligation source could not be verified; try again before resolving.")
      project.client.file_content(project.full_name, path:, ref: revision).presence ||
        raise(StaleRevisionError, "The obligation source could not be verified; try again before resolving.")
    end

    def git_revision?(revision) = revision.match?(/\A[0-9a-f]{40}\z/i)

    def resolution_record
      {
        "reason" => reason, "resolved_by_id" => user.id, "resolved_at" => Time.current.iso8601(6),
        "code_revision" => code_revision, "source_revision" => source_revision,
        "check_result_ids" => check_result_ids.sort
      }
    end

    # Append-only: a finding reopened by a recurrence and resolved again must keep
    # every earlier repair receipt (LAYERED-VERIFY-017 reopen path).
    def decision_with_appended_resolution
      finding.decision.merge("verified_repair_resolutions" => prior_resolutions + [ resolution_record ])
    end

    def prior_resolutions
      Array(finding.decision["verified_repair_resolutions"])
    end

    def obligation = finding.obligation
    def project = finding.project
  end
end
