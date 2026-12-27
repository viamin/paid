# frozen_string_literal: true

module Issues
  # Restores a PR's source issue only when its implementation-run history
  # has one unambiguous source. A run that recorded the PR's number counts
  # regardless of terminal status — the number is persisted at publication,
  # so the run can fail or be cancelled after the PR already exists.
  # Conflicting historical records are intentionally left for an operator
  # rather than guessed.
  class ReconcilePullRequestSource
    def self.call(...)
      new(...).call
    end

    # Read-only preview of source candidates for repair/reporting tools (the
    # `issues:repair_pull_request_source_links` rake task).
    def self.candidate_source_issues(pull_request) # @spec EAGER-QUEUE-012
      reconciliation = new(pull_request: pull_request)
      run_issues = reconciliation.run_sources.map(&:issue).uniq
      return run_issues if run_issues.any?

      reconciliation.sources.map(&:issue).uniq
    end

    def initialize(pull_request:, development_issue_references: nil, sync_priority_labels: true)
      @pull_request = pull_request
      @development_issue_references = development_issue_references
      @sync_priority_labels = sync_priority_labels
    end

    def call # @spec EAGER-QUEUE-009 EAGER-QUEUE-010 PRIORITY-LABEL-SYNC-006
      return pull_request unless pull_request.is_pull_request?

      matches = sources.uniq { |source| source.issue.id }
      links_changed = reconcile_links(matches)
      conflict if pull_request.parent_issue_id.blank? && run_sources.map(&:issue).uniq.many?
      reconcile_parent(matches)
      pull_request.association(:implementation_issues).reset if links_changed
      SyncPriorityLabelsToPullRequest.call_for_pull_request(pull_request:) if links_changed && @sync_priority_labels
      pull_request
    end

    # `pull_request_number` alone can't distinguish a fork PR from an
    # upstream-synced PR that happens to land on the same number (GitHub PR
    # numbers are per-repo, so collisions are ordinary — see the comment on
    # CreatePullRequestActivity#missing_pull_request_numbers). The agent_run's
    # persisted `pull_request_url` is repo-qualified, so require it to match
    # this PR's actual GitHub URL before treating the run as evidence.
    def sources
      run_sources + explicit_sources
    end

    def run_sources
      @run_sources ||= pull_request.project.agent_runs
        .where(goal: "create_pr", pull_request_number: pull_request.github_number, pull_request_url: pull_request.github_url)
        .includes(issue: :parent_issue)
        .filter_map { |run| source_issue(run.issue) }
        .uniq
        .map { |issue| Source.new(issue, "agent_run") }
    end

    private

    Source = Data.define(:issue, :evidence)

    attr_reader :pull_request

    def source_issue(issue)
      return unless issue

      issue.is_pull_request? ? issue.parent_issue : issue
    end

    def explicit_sources
      development_sources + closing_sources
    end

    def reconcile_links(matches)
      # Producing-run evidence is stronger than text or GitHub relationship
      # evidence for the same issue, so preserve it when both are present.
      desired = matches.reverse.index_by { |match| match.issue.id }
      changed = remove_obsolete_links(desired.keys)
      desired.each_value do |match|
        link = pull_request.implementation_links.find_or_initialize_by(issue: match.issue)
        link.evidence = match.evidence if link.new_record? || link.evidence != "agent_run"
        next unless link.changed?

        link.save!
        changed = true
      end
      changed
    end

    def closing_sources
      issues_for(pull_request.closing_referenced_issue_numbers, "closing_reference")
    end

    def development_sources
      return [] if @development_issue_references.nil?

      # GitHub supplies the repository identity, so a reference without one
      # cannot identify an issue in this project and is ignored.
      references = @development_issue_references.select do |reference|
        reference[:repository].to_s.casecmp?(pull_request.project.issue_target_repository)
      end
      issues_for(references.pluck(:number), "github_development")
    end

    def issues_for(numbers, evidence)
      pull_request.project.issues.where(is_pull_request: false, github_number: numbers).map do |issue|
        Source.new(issue, evidence)
      end
    end

    def remove_obsolete_links(desired_issue_ids)
      removable = pull_request.implementation_links.where(evidence: "closing_reference")
      removable = removable.or(pull_request.implementation_links.where(evidence: "github_development")) unless @development_issue_references.nil?
      removable.where.not(issue_id: desired_issue_ids).destroy_all.any?
    end

    def reconcile_parent(matches)
      run_issues = run_sources.map(&:issue).uniq
      return preserve_run_parent(run_issues.first) if run_issues.one?
      return pull_request if run_issues.many?
      return pull_request if development_parent_evidence_unavailable?

      source = matches.one? ? matches.first.issue : nil
      pull_request.update!(parent_issue: source) if pull_request.parent_issue_id != source&.id
    end

    def development_parent_evidence_unavailable?
      @development_issue_references.nil? && pull_request.implementation_links.exists?(
        issue_id: pull_request.parent_issue_id,
        evidence: "github_development"
      )
    end

    def preserve_run_parent(source)
      return pull_request.update!(parent_issue: source) if pull_request.parent_issue_id.blank?
      return conflict if pull_request.parent_issue_id != source.id

      pull_request
    end

    def conflict
      log_conflict
      pull_request
    end

    def log_conflict
      Rails.logger.warn(
        message: "github_sync.pull_request_source_conflict",
        project_id: pull_request.project_id,
        pull_request_id: pull_request.id,
        pull_request_number: pull_request.github_number
      )
    end
  end
end
