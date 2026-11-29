# frozen_string_literal: true

# Shared CI-status verification logic for auto-merge jobs.
#
# Including classes must define +ci_log_component+ (e.g. "dependabot_auto_merge"
# or "auto_release") so log messages are attributed to the correct subsystem.
module CiStatusVerification
  extend ActiveSupport::Concern

  private

  # Override in the including class to set the log-message prefix.
  def ci_log_component
    raise NotImplementedError, "#{self.class} must define #ci_log_component"
  end

  def all_checks_green?(client, project, pr_data)
    all_checks_green_internal(client, project, pr_data, raise_on_github_error: false)
  end

  def all_checks_green!(client, project, pr_data)
    all_checks_green_internal(client, project, pr_data, raise_on_github_error: true)
  end

  # Reached when the Checks API is forbidden (e.g., fine-grained tokens have
  # no Checks permission). Verifies CI via the Actions API instead. A missing
  # Actions inventory blocks merging; a combined status cannot establish that
  # no approval-blocked workflow runs exist for the current HEAD.
  def workflow_runs_or_status_green?(client, project, sha)
    workflow_runs_or_status_green_internal(client, project, sha, raise_on_github_error: false)
  end

  def workflow_runs_or_status_green!(client, project, sha)
    workflow_runs_or_status_green_internal(client, project, sha, raise_on_github_error: true)
  end

  # When Actions runs are available, they prove GitHub Actions is green but do
  # not cover third-party CI providers that only publish commit-status
  # contexts. Consult combined_status as an additional gate when possible so a
  # failing status context still blocks the merge. "pending + 0 contexts" means
  # no status-based CI was reported, so green workflow runs remain sufficient.
  def workflow_runs_and_statuses_green?(client, project, sha, runs)
    workflow_runs_and_statuses_green_internal(client, project, sha, runs, raise_on_github_error: false)
  end

  def workflow_runs_and_statuses_green!(client, project, sha, runs)
    workflow_runs_and_statuses_green_internal(client, project, sha, runs, raise_on_github_error: true)
  end

  def conclusions_green?(items)
    items.all? { |i| %w[success skipped neutral].include?(i[:conclusion]) }
  end

  # When +strict+ is false, "pending + 0 contexts" counts as "no CI configured"
  # and allows the merge — safe only when the caller has positive evidence (an
  # empty check_runs response) that no check runs exist either. When +strict+
  # is true (e.g., the Checks API was forbidden), only an explicit "success"
  # passes, since absence of statuses cannot prove absence of check runs.
  def combined_status_ok?(client, project, sha, strict:, allow_forbidden: false)
    combined_status_ok_internal(
      client,
      project,
      sha,
      strict:,
      allow_forbidden:,
      raise_on_github_error: false
    )
  end

  def combined_status_ok!(client, project, sha, strict:, allow_forbidden: false)
    combined_status_ok_internal(
      client,
      project,
      sha,
      strict:,
      allow_forbidden:,
      raise_on_github_error: true
    )
  end

  def all_checks_green_internal(client, project, pr_data, raise_on_github_error:)
    sha = pr_head_sha(pr_data)
    checks = client.check_runs_for_ref(project.full_name, sha)

    if checks.nil? || checks.empty?
      return false unless Ci::StagePolicy.merge_ready?(project: project, client: client, pr_data: pr_data, checks: [], workflow_runs: [])
      return workflow_runs_or_status_green_internal(client, project, sha, strict: false, raise_on_github_error:)
    end

    workflow_runs_green_internal(client, project, sha, checks: checks, pr_data: pr_data, raise_on_github_error:)
  rescue GithubClient::ApiError => e
    raise unless e.status == 403
    return false if Ci::StagePolicy.new(project.review_settings).active?

    Rails.logger.info(
      message: "#{ci_log_component}.check_runs_forbidden",
      project_id: project.id,
      error: e.message
    )
    workflow_runs_or_status_green_internal(client, project, sha, raise_on_github_error:)
  rescue GithubClient::Error => e
    handle_github_error(e, project, "#{ci_log_component}.check_runs_failed", raise_on_github_error:)
  end

  def workflow_runs_or_status_green_internal(client, project, sha, strict: true, raise_on_github_error:)
    runs = client.workflow_runs_for_sha(project.full_name, sha)
    return workflow_runs_and_statuses_green_internal(client, project, sha, runs, raise_on_github_error:) if runs.any?

    combined_status_ok_internal(client, project, sha, strict:, raise_on_github_error:)
  rescue GithubClient::ApiError => e
    raise unless e.status == 403

    Rails.logger.info(
      message: "#{ci_log_component}.workflow_runs_forbidden",
      project_id: project.id,
      error: e.message
    )
    false
  rescue GithubClient::Error => e
    handle_github_error(e, project, "#{ci_log_component}.workflow_runs_failed", raise_on_github_error:)
  end

  # Check-run rollups are not an authoritative inventory of Actions workflow
  # runs. GitHub can retain successful check runs while a workflow run waits
  # for approval, so pair a normal Checks response with exact-HEAD Actions
  # inventory before treating CI as green. An available empty inventory lets
  # successful check runs stand as third-party CI evidence; retrieval failures
  # still fail closed because approval-blocked Actions runs may be hidden.
  # @spec AUTO-MERGE-014
  def workflow_runs_green_internal(client, project, sha, checks:, pr_data:, raise_on_github_error:)
    runs = client.workflow_runs_for_sha(project.full_name, sha)
    current = Ci::CheckRuns.current(checks: checks, workflow_runs: runs, head_sha: sha)
    return false unless Ci::StagePolicy.merge_ready?(project: project, client: client, pr_data: pr_data, checks: current, workflow_runs: runs)

    conclusions_green?(current) && (runs.empty? || conclusions_green?(runs))
  rescue GithubClient::ApiError => e
    raise unless e.status == 403

    Rails.logger.info(
      message: "#{ci_log_component}.workflow_runs_forbidden",
      project_id: project.id,
      error: e.message
    )
    false
  rescue GithubClient::Error => e
    handle_github_error(e, project, "#{ci_log_component}.workflow_runs_failed", raise_on_github_error:)
  end

  def workflow_runs_and_statuses_green_internal(client, project, sha, runs, raise_on_github_error:)
    conclusions_green?(runs) &&
      combined_status_ok_internal(
        client,
        project,
        sha,
        strict: false,
        allow_forbidden: true,
        raise_on_github_error:
      )
  end

  def combined_status_ok_internal(client, project, sha, strict:, allow_forbidden: false, raise_on_github_error:)
    status = client.combined_status(project.full_name, sha)
    return true if status[:state] == "success"
    !strict && status[:state] == "pending" && status[:total_count] == 0
  rescue GithubClient::ApiError => e
    if allow_forbidden && e.status == 403
      Rails.logger.info(
        message: "#{ci_log_component}.combined_status_forbidden",
        project_id: project.id,
        error: e.message
      )
      return true
    end

    handle_github_error(e, project, "#{ci_log_component}.combined_status_failed", raise_on_github_error:)
  rescue GithubClient::Error => e
    handle_github_error(e, project, "#{ci_log_component}.combined_status_failed", raise_on_github_error:)
  end

  def pr_head_sha(pr_data)
    pr_data.respond_to?(:head) ? pr_data.head.sha : pr_data.dig(:head, :sha)
  end

  def pr_base_sha(pr_data)
    pr_data.respond_to?(:base) ? pr_data.base&.sha : pr_data.dig(:base, :sha)
  end

  def handle_github_error(error, project, message, raise_on_github_error:)
    raise error if raise_on_github_error

    Rails.logger.warn(
      message:,
      project_id: project.id,
      error: error.message
    )
    false
  end
end
