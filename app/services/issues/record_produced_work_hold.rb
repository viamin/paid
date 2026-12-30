# frozen_string_literal: true

module Issues
  # @spec EAGER-QUEUE-020
  # Audit and Inbox share one observation; neither grants retry authority.
  class RecordProducedWorkHold
    SOURCE = "produced_work_reconciliation"
    AUTOMATIC_WAITS = %w[inspection_pending retry_backoff rate_limit_recovery_owned active_owner newer_owner].freeze
    ACTIONS = {
      "inspection_pending" => "The eligibility sweep will inspect the owning workspace, branch and PR history before considering recovery.",
      "inventory_unavailable" => "Restore read access to the recorded owning Docker host and repository, then allow the sweep to inspect again. Unavailable inventory is not artifact absence.",
      "workspace_present" => "Recover and inspect the retained workspace on its owning host. Automatic workspace continuation is unavailable for this terminal producer; preserve its uncommitted work.",
      "branch_present" => "Preserve the remote branch revision. Automatic publication-only recovery is unavailable for this terminal producer; publish or recover that revision without replacement coding.",
      "pull_request_present" => "Use the existing branch PR for post-processing and review. Verify its source association and current head; a delivered draft is not accepted source closure.",
      "recorded_work" => "Preserve the recorded revision or side effect. Recover publication or post-processing from that artifact; automatic replacement coding is not authorized.",
      "prior_producer" => "Inspect the earlier producer's recorded artifacts and owning workspace. Resolve its recovery ownership before admitting another implementation.",
      "newer_owner" => "Follow the newer implementation owner; this historical failure cannot authorize another implementation.",
      "active_owner" => "Follow the active recovery owner; no competing implementation will be admitted.",
      "rate_limit_recovery_owned" => "The producer's in-place rate-limit recovery owns the next attempt.",
      "execution_budget_exhausted" => "Use the existing owner-authorized recovery action if applicable. Artifact absence does not grant another execution budget.",
      "retry_budget_exhausted" => "The existing issue retry allowance is exhausted. Review the retry-limited issue and its history.",
      "recovery_allowance_exhausted" => "The failure window already has a recovery attempt. Inspect that attempt; another automatic allowance cannot be minted.",
      "retry_backoff" => "Automatic recovery will be reconsidered after the issue's existing retry backoff.",
      "authorization_unavailable" => "Restore the applicable recovery authorization through the existing issue recovery controls.",
      "unsupported_source" => "Inspect the source's branch, execution context and stop reason. Automatic artifact-absence recovery does not support this source shape.",
      "paused" => "Resolve the existing issue or project pause before recovery.",
      "project_gate" => "Restore the project's existing auto-pick and scheduling authorization before recovery.",
      "project_unavailable" => "Restore the source project's active, matching ownership before recovery.",
      "cost_budget_exhausted" => "Resolve the existing cost budget stop before recovery.",
      "source_changed" => "The producer changed during inspection. The next sweep must inspect its current artifacts.",
      "admission_changed" => "Current issue eligibility or ownership changed during inspection. Resolve that admission condition before recovery."
    }.freeze

    def self.call(...) = new(...).call

    def self.reconcile_project(project)
      notices = Notification.where(account: project.account, source: SOURCE, subject_type: "Issue", resolved_at: nil)
      project.issues.where(id: notices.select(:subject_id)).find_each do |issue|
        issue.with_lock do
          source = issue.auto_pick_create_pr_admission_hold
          if source && issue.github_state == "open"
            new(issue:, source:, reason: :inspection_pending).resolve_owned_hold
          else
            Notifications::Resolve.call(account: project.account, source: SOURCE, subject: issue)
          end
        end
      end
    end

    def self.next_action(reason)
      ACTIONS.fetch(reason.to_s)
    end

    def initialize(issue:, source:, reason:, evidence: {}, successor: nil, evaluating_run: nil)
      @issue = issue
      @source = source
      @reason = reason.to_s
      @evaluating_run = evaluating_run
      @evidence = evaluating_run ? evidence.merge("owner_run_id" => evaluating_run.id) : evidence
      @successor = successor
    end

    def call
      issue.with_lock do
        current = issue.auto_pick_create_pr_admission_hold
        return unless current&.id == source.id && current.updated_at == source.updated_at
        return if !successor && resolve_owned_hold

        record_decision
        if successor
          Notifications::Resolve.call(account: project.account, source: SOURCE, subject: issue)
        else
          publish
        end
      end
    end

    def resolve_owned_hold
      runs = issue.agent_runs.where.not(id: [ source.id, @evaluating_run&.id ].compact)
      owner = runs.where(status: AgentRun::DEDUP_BLOCKING_STATUSES).first ||
        runs.where(goal: "create_pr", status: "completed").where("created_at > ? OR (created_at = ? AND id > ?)",
          source.created_at, source.created_at, source.id).order(created_at: :desc, id: :desc).first
      return false unless owner

      @reason = owner.status == "completed" ? "newer_owner" : "active_owner"
      @evidence = evidence.merge("owner_run_id" => owner.id)
      record_decision
      Notifications::Resolve.call(account: project.account, source: SOURCE, subject: issue)
      true
    end

    private

    attr_reader :issue, :source, :reason, :evidence, :successor

    def project = issue.project

    def record_decision
      previous = OrchestrationDecision.where(agent_run: source, actor: SOURCE).order(id: :desc).first
      return if previous&.outputs == payload

      OrchestrationDecision.record!(project:, issue:, agent_run: source, decision_point: SOURCE,
        action: SOURCE, status: successor ? "applied" : "deferred", signals: evidence, result: payload)
    end

    def publish
      notice = Notification.find_by(account: project.account, source: SOURCE, subject: issue)
      return if notice && notice.resolved_at.nil? && notice.metadata == payload

      blocking = !reason.in?(AUTOMATIC_WAITS)
      Notifications::Publish.call(account: project.account, source: SOURCE, subject: issue,
        severity: blocking ? :error : :info, blocking:, nav_section: "projects",
        title: "Implementation recovery held for issue ##{issue.github_number}",
        description: description,
        action_url: Rails.application.routes.url_helpers.project_agent_run_path(project, evidence["owner_run_id"] || source.id),
        metadata: payload)
    end

    def description
      artifacts = AgentRuns::ProducedWorkRecovery.artifacts_for(source).merge(evidence)
      revision = artifacts["result_commit_sha"] || artifacts["unpublished_result_commit_sha"] || artifacts["remote_head_sha"]
      observations = [
        "Source run #{source.id}; recovery owner #{evidence['owner_run_id'] || source.id}.",
        "Branch #{source.branch_name.presence || 'unrecorded'}; owning host #{artifacts['host'].presence || 'unrecorded'}.",
        ("Revision #{revision}." if revision),
        ("Workspace inventory: #{artifacts['workspaces'].map { |name, status| "#{name}: #{status}" }.join(', ')}." if artifacts["workspaces"]),
        ("Branch PRs: #{artifacts['pull_requests'].map { |pr| "##{pr['number']} at #{pr['head_sha']}" }.join(', ').presence || 'none'}." if artifacts["pull_requests"]),
        ("Inspection stopped at #{artifacts['inspection_stage']}." if reason == "inventory_unavailable"),
        self.class.next_action(reason)
      ]
      observations.compact.join(" ")
    end

    def payload
      @payload ||= {
        "source_run_id" => source.id, "source_updated_at" => source.updated_at.utc.iso8601(6),
        "owner_run_id" => evidence["owner_run_id"] || source.id, "reason" => reason,
        "recovery_kind" => recovery_kind, "artifacts" => AgentRuns::ProducedWorkRecovery.artifacts_for(source).merge(evidence),
        "successor_id" => successor&.id,
        "recommended_action" => successor ? "Follow recovery run #{successor.id}." : self.class.next_action(reason)
      }
    end

    def recovery_kind
      return "bounded_retry" if successor
      return "workspace_continuation" if reason == "workspace_present"
      return "pr_post_processing" if reason == "pull_request_present" || source.pull_request_number.present?
      return "publication" if reason.in?(%w[branch_present recorded_work])

      "admission_reconciliation"
    end
  end
end
