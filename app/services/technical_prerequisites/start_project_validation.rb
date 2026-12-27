# frozen_string_literal: true

module TechnicalPrerequisites
  class StartProjectValidation
    def self.call(...) = new(...).call

    def initialize(project:, issue:, actor:, requirement:, revision:, criterion:)
      @project, @issue, @actor = project, issue, actor
      @requirement, @revision, @criterion = requirement, revision, criterion
    end

    # @spec PARTIAL-CLOSEOUT-067
    def call
      return failure("Project update permission is required.") unless ProjectPolicy.new(actor, project).update?
      return failure("Select an issue in this project.") unless issue&.project_id == project.id
      return failure("Select an immutable commit and an explicit validation criterion.") unless revision.to_s.match?(/\A[0-9a-f]{40}\z/i) && criterion.present?
      return failure("Select an enabled non-performance recipe for this project.") unless reviewed_requirement?

      run = AgentRun.transaction do
        created = AgentRun.create!(project:, issue:, initiating_user: actor, agent_type: "internal_agent",
          synthetic: true, goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL, trigger_type: "manual",
          status: "queued", base_commit_sha: revision,
          branch_name: "prerequisite-validation-#{SecureRandom.hex(6)}",
          custom_prompt: "Validate #{criterion}", external_metadata: { RECIPE_KEY => {
            "source_kind" => "project_revision", "requirement_id" => requirement.id,
            "requirement_name" => requirement.name, "command" => requirement.command,
            "native_timeout_seconds" => requirement.native_timeout_seconds, "criterion" => criterion
          } })
        AgentRun.where(id: created.id).update_all(mcp_server_snapshot: [], tool_sidecar_snapshot: [])
        Audit::RecordEvent.call(action: "issue.updated", actor:, subject: issue,
          metadata: { operation: "queue_project_revision_validation", agent_run_id: created.id,
            revision:, requirement_id: requirement.id, criterion: })
        created.reload
      end
      ProcessRunQueueJob.perform_later
      StartValidation::Result.new(status: :queued, agent_run: run, message: "Project validation queued.")
    end

    private

    attr_reader :project, :issue, :actor, :requirement, :revision, :criterion

    def reviewed_requirement?
      requirement.check_type != "performance_measurement" && requirement.command.is_a?(String) &&
        requirement.command.present? && PreCommitRequirement.resolve(project:, user: actor).include?(requirement)
    end

    def failure(message)
      StartValidation::Result.new(status: :invalid, agent_run: nil, message:)
    end
  end
end
