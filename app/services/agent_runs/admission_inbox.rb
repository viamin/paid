# frozen_string_literal: true

module AgentRuns
  # @spec AGENT-RETRY-020
  # Notifications describe the stop. Admission still uses the original run
  # facts even if the user dismisses an alert or a notification is stale.
  class AdmissionInbox
    SOURCE = "agent_run_admission_blocked"
    PRESERVED_WORK_TITLE = "Preserved implementation work"
    PAUSE_KEY = "admission_pause"
    DEFERRALS_KEY = "admission_deferrals"
    MAX_DEFERRALS = 5

    def self.preserved_work(run)
      return if run.recoverable_rate_limited?
      return publish_interruption(run) if run.external_metadata["interrupted_docker_exec"]

      message = "Inspect run ##{run.id} for a saved revision, pull request or retained workspace. " \
                "If no result can be recovered, use Retry on the run page to authorize a fresh attempt."
      message = "Unpause the issue before retrying. #{message}" if run.issue&.paused?
      publish(run, PRESERVED_WORK_TITLE, message)
    end

    # @spec CONTAINER-RUNTIME-096
    def self.publish_interruption(run)
      notice = DockerInterruption.publish(run)
      resolve_preserved_work_notice(run)
      notice
    end
    private_class_method :publish_interruption

    def self.publish(run, title, message)
      notification = Notification.active.find_by(account_id: run.project.account_id, subject: run, source: SOURCE, user_id: nil)
      return notification if notification&.description == message

      Notifications::Publish.call(account: run.project.account, subject: run, source: SOURCE,
        title: "#{title} for run ##{run.id}", description: message, severity: :error, blocking: true,
        nav_section: "agent_runs", action_url: Rails.application.routes.url_helpers.project_agent_run_path(run.project, run),
        metadata: { "recommended_action" => message, "agent_run_id" => run.id })
    end

    def self.resolve(run)
      return resolve_preserved_work_notice(run) if run.external_metadata["interrupted_docker_exec"]

      Notifications::Resolve.call(account: run.project.account, subject: run, source: SOURCE)
    end

    def self.resolve_preserved_work_notice(run)
      # Other admission holds share this source. Only retire the old generic notice.
      Notification.transaction do
        previous = Notification.active.lock.find_by(account_id: run.project.account_id, subject: run,
          source: SOURCE, user_id: nil, title: "#{PRESERVED_WORK_TITLE} for run ##{run.id}")
        previous&.update!(resolved_at: Time.current)
      end
    end
    private_class_method :resolve_preserved_work_notice

    # Reconcile only outstanding review decisions on this PR. A later
    # follow-up may be unrelated to a preserved implementation on its issue.
    def self.resolve_superseded_reviews(run)
      return if run.source_pull_request_number.blank? || !run.create_pr_goal? || run.status == "cancelled"

      history = AgentRun.pr_history_scope(project: run.project, pr_number: run.source_pull_request_number, issue: run.issue)
      older = history.no_output.where("agent_runs.id < ?", run.id).where(goal: "create_pr", error_message: "no_changes")
      alerts = Notification.active.where(account_id: run.project.account_id, source: SOURCE, subject_type: "AgentRun",
        subject_id: older.select(:id), user_id: nil)
      alerts.includes(subject: :project).each { |alert| resolve(alert.subject) if alert.subject }
    end

    def self.defer(run, reason:, available_at: nil)
      # The scheduler may have a tentative runner or host in memory. Lock the
      # persisted queue entry so a deferral never saves that assignment.
      AgentRun.transaction do
        run = AgentRun.scheduler_unclaimed.lock.find_by(id: run.id)
        next unless run

        metadata = run.external_metadata.dup
        count = metadata.fetch(DEFERRALS_KEY, 0).to_i + 1
        metadata[DEFERRALS_KEY] = count
        if count >= MAX_DEFERRALS
          metadata[PAUSE_KEY] = reason
          run.update!(status: "paused", paused_at: Time.current, external_metadata: metadata)
          publish(run, "Execution capacity unavailable",
            "Check the runner and host capacity, then resume this run. Last blocker: #{reason.humanize}.")
        elsif available_at
          metadata["capacity_park_reason"] = reason
          run.update_columns(status: "rate_limited", rate_limited_until: available_at,
            external_metadata: metadata, updated_at: Time.current)
        else
          run.update_columns(external_metadata: metadata)
        end
        run
      end
    end
  end
end
