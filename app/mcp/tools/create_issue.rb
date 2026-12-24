# frozen_string_literal: true

module Tools
  class CreateIssue < BaseTool
    include GithubIssueToolSupport

    class DestinationChangedError < ArgumentError
      attr_reader :repository

      def initialize(repository)
        @repository = repository
        super("The destination repository changed to #{repository}")
      end
    end

    authorize :manage_issues?, ->(args) { project_for(args.fetch(:project_id)) }, policy_class: ProjectPolicy

    def self.tool_name = "create_issue"
    def self.write_operation? = true

    def self.description
      "Create a new GitHub issue on a project. Returns the issue number and URL. " \
        "Declare dependencies only inside `<!-- paid:dependencies:start -->` / `<!-- paid:dependencies:end -->` bounds. Use list items `Implementation of owner/repo#N`, `Acceptance of owner/repo#N`, or `Deployment of owner/repo#N`; put related work outside the block."
    end

    def self.input_schema
      {
        type: "object",
        properties: {
          project_id: { type: "integer", description: "The project ID" },
          title: { type: "string", description: "Issue title" },
          body: { type: "string", description: "Issue body (Markdown)", default: "" },
          labels: {
            type: "array",
            items: { type: "string" },
            description: "Label names to apply (must exist on the repo)"
          },
          assignees: {
            type: "array",
            items: { type: "string" },
            description: "GitHub usernames to assign"
          },
          confirmed: {
            type: "boolean",
            description: "Must be true to execute this write operation"
          }
        },
        required: %w[project_id title confirmed]
      }
    end

    # @spec CHAT-TOOL-CONFIRMATION-001
    def perform(project_id:, title:, confirmed: false, confirmed_repository: nil, body: "", labels: [], assignees: [])
      raise ArgumentError, "Confirmation required: set confirmed=true to create an issue" unless confirmed

      project = project_for(project_id)
      client = require_github_client!(project)
      repo = project.reload.full_name
      raise DestinationChangedError, repo if confirmed_repository && repo != confirmed_repository
      Issues::DependencyBlock.call(body) # @spec DEPENDENCY-DECLARATIONS-014, DEPENDENCY-DECLARATIONS-016

      validate_labels!(client, repo, labels) if labels.any?

      issue = client.create_issue(repo, title:, body:, labels:, assignees: Array(assignees))
      sync_local_issue!(project, issue)

      Audit::RecordEvent.call(
        action: "issue.created",
        actor: user,
        subject: project,
        metadata: { issue_number: issue.number, title:, project_id: project.id, repo:, labels: }
      )

      { number: issue.number, url: issue.html_url }
    end

    private

    def sync_local_issue!(project, github_issue)
      issue = Issues::UpsertFromGithub.call(project:, github_issue:)
      Issues::ParseDependencies.call(issue:)
      issue
    end
  end
end
