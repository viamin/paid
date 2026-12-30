# frozen_string_literal: true

module DesignDeliveries
  # @spec AUTO-MERGE-024 AUTO-MERGE-023 PARTIAL-CLOSEOUT-077
  class FollowThrough
    def self.call(...) = new(...).call

    def initialize(authorization:, client: nil)
      @authorization = authorization
      @client = client || authorization.project.client.uncached
      @scope = Scope.new(authorization:, client: @client)
    end

    def call
      return :completed if authorization.reload.completed_at?
      return :authority_changed unless authorization.current?
      remote = scope.pull_request
      return :head_changed unless remote&.head&.sha == authorization.head_sha
      return :authority_changed unless scope.current?
      return :closed_unmerged if remote.state == "closed" && !remote.merged

      unless remote.merged
        return :merge_blocked unless merge_eligible? && scope.current?

        result = client.merge_pull_request(authorization.repository, authorization.pull_request.github_number,
          merge_method: Automation::Configuration::AutoMerge.from_project(authorization.project).merge_method, expected_head_sha: authorization.head_sha)
        return :merge_pending unless result.merged

        remote = scope.pull_request
      end
      return :merge_pending unless ObserveDelivery.call(authorization:, remote:)

      Finish.call(authorization:, client:, scope:)
    end

    private

    attr_reader :authorization, :client, :scope

    def merge_eligible?
      VerifyMerge.new(project: authorization.project, client:, issue: authorization.pull_request,
        logger: Rails.logger).call(head_sha: authorization.head_sha)
    end
  end
end
