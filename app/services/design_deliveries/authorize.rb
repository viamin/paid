# frozen_string_literal: true

module DesignDeliveries
  # @spec AUTO-MERGE-024
  class Authorize
    def self.call(...) = new(...).call

    def initialize(issue:, pull_request:, actor:, head_sha:, intent_revision:, criteria:, client: nil)
      @issue, @pull_request, @actor = issue, pull_request, actor
      @head_sha, @intent_revision, @criteria = head_sha, intent_revision, criteria
      @client = client || issue.project.client.uncached
    end

    def call
      raise Pundit::NotAuthorizedError unless ProjectPolicy.new(actor, issue.project).delegate_merge?
      raise ArgumentError, "A source issue and PR in the same repository are required" unless
        issue.project_id == pull_request.project_id && !issue.is_pull_request? && pull_request.is_pull_request?
      raise ArgumentError, "An open design issue is required" unless issue.github_state == "open"
      raise ArgumentError, "Reviewed intent changed" unless intent_revision == PartialCloseouts::Assessment.intent_revision_for(issue.reload)

      remote = client.pull_request(issue.project.full_name, pull_request.github_number)
      raise ArgumentError, "Reviewed head changed or PR is closed" unless remote&.head&.sha == head_sha && remote.state == "open" && !remote.merged

      issue.with_lock do
        raise Pundit::NotAuthorizedError unless ProjectPolicy.new(actor, issue.project).delegate_merge?
        raise ArgumentError, "Reviewed intent changed" unless intent_revision == PartialCloseouts::Assessment.intent_revision_for(issue)

        existing = DesignDeliveryAuthorization.find_by(issue:, revoked_at: nil)
        return duplicate(existing) if existing

        DesignDeliveryAuthorization.create!(account: issue.project.account, project: issue.project,
          issue:, pull_request:, authorized_by: actor, repository: issue.project.full_name,
          repository_id: issue.project.github_id, head_sha:, intent_revision:, criteria:)
      end
    end

    private

    attr_reader :issue, :pull_request, :actor, :head_sha, :intent_revision, :criteria, :client

    def duplicate(existing)
      return existing if existing.authorized_by_id == actor.id && existing.pull_request_id == pull_request.id &&
        existing.head_sha == head_sha && existing.intent_revision == intent_revision && existing.criteria == criteria

      raise ArgumentError, "Revoke the existing design authorization before replacing it"
    end
  end
end
