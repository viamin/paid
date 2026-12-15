# frozen_string_literal: true

module PullRequests
  # Clears an escalation on behalf of the owner, without waiting for a scan
  # cycle. Deciding what the pull request needs next is the scanner's job, so
  # this queues no run — clearing the hold returns the PR to the scan, which
  # picks the work on its next pass.
  #
  # The clearing lands on the phase the live provider pull request shows: a
  # draft returns to the automation-managed `restarted` path, everything else
  # to `ready`. The draft state is resolved from the provider before the one
  # clearing, because a PR that was already draft when its escalation was
  # dismissed has no draft-conversion event for the scan's ready-phase
  # restart to consume — a ready phase written for a live draft rescans
  # forever without dispatching work. A live record that cannot be fetched
  # refuses the unblock and preserves the escalation rather than guessing a
  # phase; the owner can retry.
  #
  # For a `pr_auto_continue_token_limit` escalation, +Issue#clear_escalation!+
  # snapshots the current recorded spend and grants one additional allowance
  # equal to the current project cap. Because this
  # path is reachable from any project member with `run_agent?` (unlike the
  # label-removal and draft-conversion paths, which require repo-write access
  # by an allowlisted GitHub user), the waiver is recorded as an
  # OrchestrationDecision and a structured log event so the actor, the PR,
  # and the escalation reason survive as an audit trail.
  #
  # @spec PR-ESCALATION-014 @spec PR-ESCALATION-015 @spec PR-ESCALATION-016
  # @spec PR-ESCALATION-034
  class Unblock
    ESCALATED_LABEL = Issue::ESCALATED_LABEL

    Result = Data.define(:success, :error, :pull_request) do
      def success? = success
    end

    def self.call(...) = new(...).call

    def initialize(pull_request:, actor: nil)
      @pull_request = pull_request
      @actor = actor
    end

    def call
      draft = live_draft_state
      return failure(:draft_state_unavailable) if draft.nil?

      error = nil
      prior_escalation_reason = nil
      token_limit_allowance_granted = false

      # Guards run inside the lock against reloaded state: a concurrent
      # MarkEscalatedActivity or a PR closing between render and click would
      # otherwise pass a stale check and clear anyway.
      pull_request.with_lock do
        if pull_request.github_state != "open"
          error = :not_open
        elsif !pull_request.escalated_phase?
          error = :not_escalated
        else
          prior_escalation_reason = pull_request.pr_escalation_reason
          token_limit_allowance_granted = prior_escalation_reason == Issue::PR_ESCALATION_REASON_PR_AUTO_CONTINUE_TOKEN_LIMIT
          pull_request.clear_escalation!(draft: draft)
        end
      end

      return failure(error) if error

      record_audit_trail(prior_escalation_reason: prior_escalation_reason,
        token_limit_allowance_granted: token_limit_allowance_granted,
        draft: draft)
      remove_escalated_label
      Result.new(success: true, error: nil, pull_request: pull_request)
    end

    private

    attr_reader :pull_request, :actor

    # The provider record is the only authority on the PR's draft state — the
    # same live read the scan uses, fetched before the row lock like every
    # provider call. A failed or empty read fails the unblock closed: no
    # invented phase, no counters reset, no label removal.
    # @spec PR-ESCALATION-034
    def live_draft_state
      pr_data = live_pr_client&.pull_request(live_pr_repo, pull_request.github_number)
      if pr_data.nil?
        log_draft_state_unavailable
        return nil
      end

      pr_data.draft == true
    rescue GithubClient::Error, Faraday::Error => e
      log_draft_state_unavailable(error: e)
      nil
    end

    # Mirrors the scanner's PR fetch repository choice: an upstream-sourced
    # PR lives in the upstream repository, not the project's own.
    def live_pr_repo
      project = pull_request.project
      if pull_request.source == Issue::UPSTREAM_PULL_REQUEST_SOURCE
        project.upstream_full_name
      else
        project.full_name
      end
    end

    def live_pr_client
      project = pull_request.project
      return project.git_push_fallback_client || project.client if pull_request.source == Issue::UPSTREAM_PULL_REQUEST_SOURCE

      project.client
    end

    def log_draft_state_unavailable(error: nil)
      Rails.logger.warn({
        message: "pr_escalation.draft_state_unavailable",
        issue_id: pull_request.id,
        pr_number: pull_request.github_number,
        project_id: pull_request.project_id,
        error_class: error&.class&.name,
        error: error&.message
      }.compact)
    end

    def record_audit_trail(prior_escalation_reason:, token_limit_allowance_granted:, draft:)
      OrchestrationDecision.record(
        project: pull_request.project,
        issue: pull_request,
        decision_point: "manual_unblock",
        action: "dismiss_escalation",
        status: "applied",
        signals: {
          prior_escalation_reason: prior_escalation_reason,
          token_limit_allowance_granted: token_limit_allowance_granted,
          actor_user_id: actor&.id,
          actor_email: actor&.email,
          draft: draft
        },
        result: {
          phase: pull_request.pr_review_phase,
          escalation_cleared: true
        }
      )

      Rails.logger.info(
        message: "pr_escalation.manual_unblock",
        component: "pr_review",
        issue_id: pull_request.id,
        pr_number: pull_request.github_number,
        project_id: pull_request.project_id,
        prior_escalation_reason: prior_escalation_reason,
        token_limit_allowance_granted: token_limit_allowance_granted,
        actor_user_id: actor&.id
      )
    end

    # Best-effort: the local clearing is what unblocks automation, and a GitHub
    # failure must not leave it half-applied. A stale label on a PR that is no
    # longer escalated does not re-escalate anything, and the next sync
    # reconciles it.
    def remove_escalated_label
      project = pull_request.project
      client = project.client
      return unless client

      client.remove_label_from_issue(project.full_name, pull_request.github_number, ESCALATED_LABEL)
    rescue GithubClient::Error, Faraday::Error => e
      Rails.logger.warn(
        message: "pr_escalation.label_removal_failed",
        issue_id: pull_request.id,
        pr_number: pull_request.github_number,
        error_class: e.class.name,
        error: e.message
      )
    end

    def failure(error)
      Result.new(success: false, error: error, pull_request: pull_request)
    end
  end
end
