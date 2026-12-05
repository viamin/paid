# frozen_string_literal: true

module Issues
  # Reconciles a pull request's priority labels to match its linked issue's
  # whenever the issue's priority label set changes after PR creation
  # (#4249). CreatePullRequestActivity#inherited_priority_labels only copies
  # priority labels once, at PR creation; this keeps them in sync for the
  # life of the PR by adding newly-set priority labels and removing ones the
  # issue no longer carries. Only labels in project.priority_label_names are
  # ever touched — human-added non-priority labels are untouched.
  # @spec PRIORITY-LABEL-SYNC-001 PRIORITY-LABEL-SYNC-002 PRIORITY-LABEL-SYNC-003 PRIORITY-LABEL-SYNC-004 PRIORITY-LABEL-SYNC-005
  class SyncPriorityLabelsToPullRequest
    # Inline entry point (Issues::UpsertFromGithub sync path): a transient
    # GithubClient::Error is logged (PRIORITY-LABEL-SYNC-004) and retried
    # asynchronously (PRIORITY-LABEL-SYNC-005) rather than raised — the
    # issue's new labels are already persisted at this point, so a later
    # sync of the unchanged issue will not re-trigger the reconciliation.
    def self.call(issue:, project:)
      reconcile(issue: issue, project: project)
    rescue GithubClient::Error
      SyncPriorityLabelsToPullRequestJob.perform_later(issue_id: issue.id)
    end

    # Raised-error entry point for the retry job: same reconciliation, but a
    # GithubClient::Error propagates so the job's retry_on policy drives
    # bounded backoff instead of enqueueing another job here.
    # @spec PRIORITY-LABEL-SYNC-005
    def self.call!(issue:)
      reconcile(issue: issue, project: issue.project)
    end

    def self.call_for_pull_request!(pull_request:)
      reconcile_pull_request(project: pull_request.project, pull_request: pull_request)
    end

    # Reconcile when the implementation relation itself changes. This is
    # deliberately separate from issue-label changes: a P1 issue can be
    # linked after its last label update.
    def self.call_for_pull_request(pull_request:) # @spec PRIORITY-LABEL-SYNC-006
      return unless pull_request.is_pull_request?

      reconcile_pull_request(project: pull_request.project, pull_request: pull_request)
    rescue GithubClient::Error
      SyncPriorityLabelsToPullRequestJob.perform_later(pull_request_id: pull_request.id)
    end

    def self.reconcile(issue:, project:)
      return unless project.inherit_priority_labels?

      pull_requests_for(issue).each do |pull_request|
        to_add, to_remove, overridden = label_diff(project, pull_request, fallback_issue: issue)
        record_matching_inheritance(pull_request, to_add:, to_remove:, overridden:)
        next if to_add.empty? && to_remove.empty?

        reconcile_labels(project, pull_request, to_add: to_add, to_remove: to_remove)
      end
    end
    private_class_method :reconcile

    def self.reconcile_pull_request(project:, pull_request:)
      return unless project.inherit_priority_labels?
      return unless pull_request.github_state == "open"

      to_add, to_remove, overridden = label_diff(project, pull_request)
      record_matching_inheritance(pull_request, to_add:, to_remove:, overridden:)
      reconcile_labels(project, pull_request, to_add:, to_remove:) unless to_add.empty? && to_remove.empty?
    end
    private_class_method :reconcile_pull_request

    def self.pull_requests_for(issue)
      (issue.implementation_pull_requests.where(github_state: "open") + [ issue.associated_paid_pull_request ]).compact.uniq
    end
    private_class_method :pull_requests_for

    def self.label_diff(project, pull_request, fallback_issue: nil)
      desired = highest_priority_labels(project, pull_request, fallback_issue:)
      current = project.priority_labels_among(pull_request.labels)
      return [ [], [], true ] if explicit_override?(pull_request, current, desired)

      [ desired - current, current - desired, false ]
    end
    private_class_method :label_diff

    # A human override replaces the priority label Paid inherited; it does
    # not keep that label next to a different one. A pull request that still
    # carries the inherited label on top of the desired label is a removal
    # Paid could not complete, so the queued retry has to repair it instead
    # of preserving it as an explicit choice.
    def self.explicit_override?(pull_request, current, desired)
      inherited = pull_request.inherited_priority_label
      return (current - desired) != [ inherited ] if inherited.present?

      current.any? && current != desired && !paid_inherited_priority?(pull_request)
    end
    private_class_method :explicit_override?

    def self.paid_inherited_priority?(pull_request)
      return true if pull_request.implementation_links.exists?(evidence: "agent_run")

      pull_request.project.agent_runs.exists?(
        goal: "create_pr",
        pull_request_number: pull_request.github_number,
        pull_request_url: pull_request.github_url
      )
    end
    private_class_method :paid_inherited_priority?

    def self.record_matching_inheritance(pull_request, to_add:, to_remove:, overridden:)
      return if overridden || to_add.any? || to_remove.any? || pull_request.inherited_priority_label.present?

      pull_request.update!(inherited_priority_label: pull_request.project.priority_labels_among(pull_request.labels).first)
    end
    private_class_method :record_matching_inheritance

    def self.highest_priority_labels(project, pull_request, fallback_issue: nil)
      issues = pull_request.implementation_issues.to_a
      issues << pull_request.parent_issue if pull_request.parent_issue
      issues << fallback_issue if fallback_issue
      labels = issues.flat_map { |issue| project.priority_labels_among(issue.labels) }
      project.priority_label_names.filter_map { |label| label if labels.include?(label) }.first(1)
    end
    private_class_method :highest_priority_labels

    def self.reconcile_labels(project, pull_request, to_add:, to_remove:)
      client = project.client
      return unless client

      removal_result = apply_label_changes(client, project, pull_request, to_add: to_add, to_remove: to_remove)
      return log_reconcile_suppressed(project, pull_request) if removal_result[:suppressed]

      persist_local_labels(project, pull_request, to_add: to_add, removed: removal_result[:removed], failed: removal_result[:failed])
      raise_removal_failure(removal_result[:failed])
      log_reconciled(project, pull_request, added: to_add, removed: removal_result[:removed])
    rescue GithubClient::Error => e
      log_reconcile_failed(project, pull_request, e)
      raise
    end
    private_class_method :reconcile_labels

    # Suppressed writes must not leak into local state: GitHub still holds the
    # old labels, so persisting the diff would record mutations that never
    # happened.
    # @spec LABEL-INTEGRATION-004
    def self.apply_label_changes(client, project, pull_request, to_add:, to_remove:)
      add_result = client.add_labels_to_issue(project.full_name, pull_request.github_number, to_add) if to_add.any?

      removal = { removed: [], failed: [] }
      if to_remove.any?
        removal = client.remove_labels_from_issue(project.full_name, pull_request.github_number, to_remove)
      end

      return removal.merge(suppressed: true) if GithubClient.label_write_suppressed?(add_result) ||
        GithubClient.label_write_suppressed?(removal)

      removal
    end
    private_class_method :apply_label_changes

    def self.log_reconcile_suppressed(project, pull_request)
      Rails.logger.info(
        message: "github_sync.priority_labels_reconcile_suppressed",
        project_id: project.id,
        pull_request_id: pull_request.id,
        github_number: pull_request.github_number
      )
    end
    private_class_method :log_reconcile_suppressed

    def self.raise_removal_failure(failed)
      return if failed.empty?

      raise GithubClient::ApiError, "Failed to remove priority labels: #{failed.pluck(:label).join(', ')}"
    end
    private_class_method :raise_removal_failure

    # A failed removal leaves the stale label on the pull request. Keeping the
    # previously inherited label in that case is what lets the retry tell the
    # pending removal apart from a human override.
    def self.persist_local_labels(project, pull_request, to_add:, removed:, failed:)
      pull_request.with_lock do
        labels = ((pull_request.labels - removed) + to_add).uniq
        attributes = { labels: labels }
        attributes[:inherited_priority_label] = project.priority_labels_among(labels).first if failed.empty?
        pull_request.update!(attributes)
      end
    end
    private_class_method :persist_local_labels

    def self.log_reconciled(project, pull_request, added:, removed:)
      Rails.logger.info(
        message: "github_sync.priority_labels_reconciled",
        project_id: project.id,
        pull_request_id: pull_request.id,
        github_number: pull_request.github_number,
        added: added,
        removed: removed
      )
    end
    private_class_method :log_reconciled

    def self.log_reconcile_failed(project, pull_request, error)
      Rails.logger.warn(
        message: "github_sync.priority_labels_reconcile_failed",
        project_id: project.id,
        pull_request_id: pull_request.id,
        github_number: pull_request.github_number,
        error: error.message
      )
    end
    private_class_method :log_reconcile_failed
  end
end
