# frozen_string_literal: true

module AgentRuns
  # @spec CONTAINER-RUNTIME-096
  class DockerInterruption
    SOURCE = "agent_run_docker_interrupted"

    def self.publish(run)
      details = run.external_metadata.fetch("interrupted_docker_exec")
      title = case details["operation"]
      when "upload_input" then "Docker input upload failed"
      when "launch" then "Docker launch unconfirmed"
      when "inspect_exec" then "Docker execution status unconfirmed"
      when "read_output"
        details["reason"] == "output_limit" ? "Agent output exceeded the capture limit" : "Docker agent output incomplete"
      else "Docker execution interrupted"
      end
      message = "Check the original run and any retained workspace for changes. " \
                "Once execution has stopped, use Retry if a fresh attempt is needed."
      message = "Unpause the issue before retrying. #{message}" if run.issue&.paused?
      notification = Notification.active.find_by(account_id: run.project.account_id, subject: run, source: SOURCE, user_id: nil)
      return notification if notification&.description == message

      Notifications::Publish.call(account: run.project.account, subject: run, source: SOURCE,
        title: "#{title} for run ##{run.id}", description: message, severity: :error, blocking: true,
        nav_section: "agent_runs", action_url: Rails.application.routes.url_helpers.project_agent_run_path(run.project, run),
        metadata: { "recommended_action" => message, "agent_run_id" => run.id })
    end

    def self.resolve(run)
      Notifications::Resolve.call(account: run.project.account, subject: run, source: SOURCE)
    end
  end
end
