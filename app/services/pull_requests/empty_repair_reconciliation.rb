# frozen_string_literal: true

module PullRequests
  # Reconciles an existing implementation PR whose current named-base range is
  # empty. An empty range is evidence about the PR, never proof that its source
  # issue was delivered. The source-closure assessment remains the semantic
  # authority for the only no-change closeout that can be represented.
  # @spec FOCUSED-RUN-008 PARTIAL-CLOSEOUT-029
  class EmptyRepairReconciliation
    Result = Data.define(:outcome, :base_sha, :head_sha)

    def self.call(...) = new(...).call

    def self.record!(...) = new(...).record!

    def initialize(pull_request:, agent_run:, client:)
      @pull_request = pull_request
      @agent_run = agent_run
      @client = client
    end

    def call
      return result(:not_applicable) unless pull_request && existing_implementation_pr?
      return result(:active_owner) if active_owner?

      before = refs
      return result(:comparison_unavailable) unless valid_refs?(before)

      files = client.detailed_pull_request_files(
        project.full_name, pull_request.github_number, base_sha: before[:base], head_sha: before[:head]
      )

      after = refs
      return result(:comparison_moved, before) unless before == after
      return result(:not_applicable, before) unless files.empty?

      disposition = PartialCloseouts::SourceClosureDisposition.call(
        issue: source_issue, assessment: PartialCloseouts::Assessment.call(source_issue).assessment
      ).fetch("disposition")
      result(disposition == PartialCloseouts::SourceClosureDisposition::CLOSE ? :already_represented : :withdrawn, before)
    rescue GithubClient::ComparisonMovedError
      result(:comparison_moved, before)
    rescue GithubClient::Error, Faraday::Error
      result(:comparison_unavailable, before)
    end

    def record!
      outcome = call
      return outcome unless recordable?(outcome)

      Project.find(project.id).with_lock do
        outcome = result(:active_owner, outcome_refs(outcome)) if reconciliation_outcome?(outcome) && active_owner?
        agent_run.update!(reconciliation: agent_run.reconciliation.merge("empty_repair_reconciliation" => reconciliation(outcome)))
        outcome
      end
    end

    private

    attr_reader :agent_run, :client, :pull_request

    def project = pull_request.project
    def source_issue = pull_request.parent_issue

    def existing_implementation_pr?
      pull_request.is_pull_request? && pull_request.github_state == "open" && source_issue.present?
    end

    def active_owner?
      AgentRun.uncached do
        project.agent_runs.where(source_pull_request_number: pull_request.github_number)
          .where(status: AgentRun::UNFINISHED_STATUSES).where.not(id: agent_run.id).exists?
      end
    end

    def refs = client.pull_request_ref_oids(project.full_name, pull_request.github_number, named_base: true)

    def valid_refs?(value)
      value.is_a?(Hash) && %i[base head].all? { |key| value[key].is_a?(String) && value[key].match?(/\A[0-9a-f]{40}\z/) }
    end

    def result(outcome, refs = nil)
      Result.new(outcome:, base_sha: refs&.fetch(:base, nil), head_sha: refs&.fetch(:head, nil))
    end

    def recordable?(outcome)
      outcome.outcome != :not_applicable
    end

    def reconciliation_outcome?(outcome)
      %i[already_represented withdrawn].include?(outcome.outcome)
    end

    def outcome_refs(outcome)
      { base: outcome.base_sha, head: outcome.head_sha }.compact
    end

    def reconciliation(outcome)
      { "outcome" => outcome.outcome.to_s, "base_sha" => outcome.base_sha, "head_sha" => outcome.head_sha,
        "recorded_at" => Time.current.iso8601 }.compact
    end
  end
end
