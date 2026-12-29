# frozen_string_literal: true

module Tools
  # @spec AUTO-MERGE-022
  class ManageDesignDelivery < BaseTool
    authorize :delegate_merge?, ->(args) { project_for(args.fetch(:project_id)) }, policy_class: ProjectPolicy

    def self.tool_name = "manage_design_delivery"
    def self.write_operation? = true
    def self.mcp_available? = true
    def self.description
      "Inspect, approve and delegate one design revision, or revoke it. Approval explicitly delegates merge and verified design issue closure, including with auto-merge off. Requires user confirmation of the exact head, intent revision and criteria. Does not submit a GitHub review."
    end

    def self.input_schema
      { type: "object", properties: {
        project_id: { type: "integer" }, issue_id: { type: "integer" }, pull_request_id: { type: "integer" },
        action: { type: "string", enum: %w[inspect approve revoke] }, confirmed: { type: "boolean" },
        delivery_kind: { type: "string", enum: [ "design" ] }, head_sha: { type: "string" },
        intent_revision: { type: "string" }, criteria: { type: "array", items: { type: "string" }, minItems: 1, maxItems: 50 }
      }, required: %w[project_id issue_id action] }
    end

    def perform(project_id:, issue_id:, action:, confirmed: false, **input)
      project = project_for(project_id)
      issue = project.issues.issues_only.find(issue_id)
      return inspect_delivery(project, issue, input) if action == "inspect"
      raise ArgumentError, "Confirmation required for design delivery" unless confirmed

      authorization = case action
      when "approve"
        raise ArgumentError, "Explicit design delivery scope is required" unless input[:delivery_kind] == "design"

        approve(project, issue, input)
      when "revoke"
        DesignDeliveryAuthorization.find_by!(project:, issue:, revoked_at: nil).tap { |record| record.update!(revoked_at: Time.current) }
      else
        raise ArgumentError, "Unknown design delivery action"
      end
      { id: authorization.id, head_sha: authorization.head_sha, issue_id: authorization.issue_id,
        revoked: authorization.revoked_at.present?, last_outcome: authorization.last_outcome }
    end

    private

    def approve(project, issue, input)
      pr = project.issues.pull_requests_only.find(input.fetch(:pull_request_id))
      authorization = DesignDeliveries::Authorize.call(issue:, pull_request: pr, actor: user,
        **input.slice(:head_sha, :intent_revision, :criteria))
      DesignDeliveryJob.perform_later(project.id, authorization.id)
      authorization
    end

    def inspect_delivery(project, issue, input)
      pr = project.issues.pull_requests_only.find(input.fetch(:pull_request_id))
      remote = project.client.uncached.pull_request(project.full_name, pr.github_number)
      { repository: project.full_name, pull_request_id: pr.id, head_sha: remote.head.sha,
        issue_id: issue.id, title: issue.title, body: issue.body,
        intent_revision: PartialCloseouts::Assessment.intent_revision_for(issue),
        authority: "One-time design delivery only; existing holds and repository protections remain in force." }
    end

    def project_for(id)
      @projects ||= {}
      @projects[id] ||= policy_scope(Project).find(id)
    end
  end
end
