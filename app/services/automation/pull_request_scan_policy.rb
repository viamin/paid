# frozen_string_literal: true

module Automation
  # Shared activation scope and author trust for scanning and delayed verification.
  # @spec FOCUSED-RUN-020
  module PullRequestScanPolicy
    include LabelPolicy

    private

    # @spec AUTOMATION-ACTIVATION-003 @spec AUTO-MERGE-008 LABEL-CONTROL-006
    # @spec LABEL-CONTROL-007 — Ignored-mode projects use Paid-local PR and
    # parent activation state together with Paid-run linkage, never labels.
    def activation_scannable_prs(project, candidate_prs, verify_parent_trust: true)
      if project.label_integration_mode == "ignored"
        return ignored_mode_scannable_prs(project, candidate_prs) if project.auto_scan_prs

        return candidate_prs.none
      end

      if project.auto_scan_prs
        return candidate_prs.where("labels @> ?", [ project.automation_label_name ].to_json)
      end

      labels = [
        project.feature_activation_label_for("auto_scan_prs"),
        project.feature_activation_label_for("auto_merge"),
        project.feature_activation_label_for("auto_fix_merge_conflicts")
      ].compact.uniq
      return candidate_prs.none if labels.empty?

      labels.reduce(candidate_prs.none) do |scope, label|
        scope.or(candidate_prs.where("labels @> ?", [ label ].to_json))
      end.or(candidate_prs.where(parent_issue_id: catchall_parent_issue_ids(project, candidate_prs, verify_trust: verify_parent_trust)))
    end

    # Explicit PR activation admits externally opened PRs. A paid-activated
    # parent admits its child PRs, and Paid-run linkage preserves existing
    # generated-PR scanning. Explicit deactivation wins over all three paths.
    # @spec LABEL-CONTROL-007
    def ignored_mode_scannable_prs(project, candidate_prs)
      activated_parent_ids = project.issues.paid_activated.select(:id)
      activated_prs = candidate_prs.paid_activated
      parent_activated_prs = candidate_prs.where(parent_issue_id: activated_parent_ids)

      paid_linked_scannable_prs(project, candidate_prs)
        .or(activated_prs)
        .or(parent_activated_prs)
        .where("issues.paid_activation_state IS NULL OR issues.paid_activation_state != ?", "deactivated")
    end

    # Scoped to PRs a Paid agent run already linked back to the project.
    # A parent_issue_id alone is user-declared GitHub content and is not
    # Paid-work evidence; parent-linked PRs are instead admitted by the
    # separately scoped paid-activated-parent path above. An agent run's
    # pull_request_number is stamped when the PR is published, so a just-
    # published PR is in scope before sync arrives.
    # @spec LABEL-CONTROL-007
    def paid_linked_scannable_prs(project, candidate_prs)
      agent_run_pr_numbers = AgentRun
        .where(project_id: project.id)
        .where.not(pull_request_number: nil)
        .select(:pull_request_number)

      candidate_prs.where(
        "issues.github_number IN (?)",
        agent_run_pr_numbers
      )
    end

    # @spec LABEL-CONTROL-007 — A local activation is an authorized operator
    # decision. Parent activation carries that decision to its child PRs.
    def authorized_for_automation_scan?(project, issue)
      return true if project.trusted_github_author?(issue.github_creator_login)
      return true if dependency_update_bot_author?(issue.github_creator_login)

      if project.paid_local_activation?
        return true if issue.paid_activated?
        return true if trusted_issue_catchall_for_pr?(project, issue)

        Rails.logger.warn(
          message: "pr_scanner.untrusted_pr_blocked",
          project_id: project.id,
          issue_id: issue.id,
          pr_number: issue.github_number,
          creator: issue.github_creator_login,
          reason: "ignored_mode_untrusted_author"
        )
        return false
      end

      # Setting-on projects build their scan set from the automation label, so
      # a trusted-added automation label must still authorize an untrusted
      # creator there — activation labels are additive-only (#3804 rule 3) and
      # must never become a requirement. Setting-off projects never reach this
      # check with an automation-only-labeled PR: their scan set comes from
      # activation labels (or the catchall parent) alone.
      return true if issue.has_label?(project.automation_label_name) &&
        trusted_user_added_label?(project, issue, project.automation_label_name)
      return true if trusted_pr_activation?(project, issue)
      return true if trusted_issue_catchall_for_pr?(project, issue)

      Rails.logger.warn(
        message: "pr_scanner.untrusted_pr_blocked",
        project_id: project.id,
        issue_id: issue.id,
        pr_number: issue.github_number,
        creator: issue.github_creator_login,
        label: project.feature_activation_label_for("auto_scan_prs")
      )
      false
    end

    # @spec AUTOMATION-ACTIVATION-006
    def trusted_pr_activation?(project, issue)
      return false if project.paid_local_activation?

      %w[auto_scan_prs auto_merge auto_fix_merge_conflicts].any? do |feature|
        label = project.feature_activation_label_for(feature)
        label.present? && issue.has_label?(label) && trusted_user_added_label?(project, issue, label)
      end
    end

    # @spec AUTOMATION-ACTIVATION-003 @spec AUTOMATION-ACTIVATION-006
    # @spec LABEL-CONTROL-007 — In ignored mode the catchall label has no
    # analog on parent issues; the activation signal is paid_activation_state.
    def trusted_issue_catchall_for_pr?(project, issue)
      parent_issue = issue.parent_issue
      return false unless parent_issue

      if project.paid_local_activation?
        return parent_issue.paid_activated?
      end

      label = project.feature_activation_label_for("paid_in_full")
      label.present? && parent_issue.has_label?(label) && trusted_user_added_label?(project, parent_issue, label)
    end

    # Label pre-filter happens in SQL (jsonb containment, like the rest of
    # this file) so only labeled issues are loaded and trust-checked — each
    # surviving issue costs one issue-events GitHub API call. We restrict
    # candidates to parents referenced by open candidate PRs because the
    # consumer (`parent_issue_id: ids` against candidate_prs) cannot return
    # PRs whose parent isn't in the candidate set, and a project-wide scan
    # grows unboundedly with every paid-in-full issue ever labeled —
    # crashing GitHub rate limits on setting-off projects with history.
    def catchall_parent_issue_ids(project, candidate_prs, verify_trust: true)
      label = project.feature_activation_label_for("paid_in_full")
      return project.issues.none.select(:id) unless label.present?

      referenced_ids = candidate_prs.where.not(parent_issue_id: nil).select(:parent_issue_id)
      parents = project.issues
        .where(is_pull_request: false, id: referenced_ids)
        .where("labels @> ?", [ label ].to_json)
      return parents.select(:id) unless verify_trust

      parents.select { |issue| trusted_user_added_label?(project, issue, label) }.map(&:id)
    end

    def dependency_update_bot_author?(login)
      return false if login.blank?

      Project::DEPENDENCY_UPDATE_BOT_AUTHORS.include?(login.downcase)
    end
  end
end
