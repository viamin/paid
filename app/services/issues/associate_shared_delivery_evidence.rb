# frozen_string_literal: true

module Issues
  # Records a deliberate operator authorization without changing the PR's true parent.
  # @spec PARTIAL-CLOSEOUT-063 PARTIAL-CLOSEOUT-075
  class AssociateSharedDeliveryEvidence
    def self.call(...) = new(...).call
    def initialize(issue:, pull_request:, actor:, admit_closed_source: false)
      @issue = issue
      @pull_request = pull_request
      @actor = actor
      @admit_closed_source = admit_closed_source
    end
    def call
      authorize!
      issue.with_lock do
        assert_admissible_source!
        SharedDeliveryEvidenceAssociation.create!(account: issue.project.account, project: issue.project,
          issue:, pull_request:, authorized_by: actor, pull_request_url: canonical_pull_request_url,
          revision: pull_request.merged_commit_sha)
      end
    end
    private
    attr_reader :actor, :issue, :pull_request, :admit_closed_source

    # PARTIAL-CLOSEOUT-063 admits associations only from open source issues;
    # the guard runs under the issue lock so a concurrently closed target
    # cannot slip past admission. A delegated design delivery
    # (PARTIAL-CLOSEOUT-075) may instead admit a source already recorded
    # closed by sync — its authorized merge is the delivery itself — while
    # the report-only audit and guarded closeout keep deciding acceptance.
    def assert_admissible_source!
      return if admit_closed_source && closed_source_issue?

      raise ArgumentError, "An open source issue is required" unless open_source_issue?
    end

    def open_source_issue?
      !issue.is_pull_request? && issue.github_state == "open"
    end

    def closed_source_issue?
      !issue.is_pull_request? && issue.github_state == "closed"
    end

    def authorize!
      raise Pundit::NotAuthorizedError unless ProjectPolicy.new(actor, issue.project).manage_issues?
    end

    def canonical_pull_request_url
      SharedDeliveryEvidenceAssociation.canonical_url_for(pull_request)
    end
  end
end
