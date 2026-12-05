# frozen_string_literal: true

require "digest"
require "set"

module PullRequests
  # Records an explicitly selected evidence-only report without treating its
  # prose as a request for code changes.
  # @spec FOCUSED-RUN-016
  class RecordOperatorAcceptanceReport
    Result = Data.define(:event, :created) do
      def created? = created
    end

    ACTION = "pull_request.operator_acceptance_report_recorded"

    def self.call(...) = new(...).call

    def self.recorded_identities(pull_request:, revision:)
      pull_request.project.account.account_activity_events.where(action: ACTION, subject: pull_request)
        .where("metadata ->> 'revision' = ?", revision)
        .pluck(Arel.sql("metadata ->> 'report_identity'")).to_set
    end

    def self.identity_for(pull_request:, comment:, revision:)
      [ pull_request.id, comment.id, Digest::SHA256.hexdigest(comment.body.to_s), revision ].join(":")
    end

    def initialize(pull_request:, actor:, comment_id:, environment:, results:, unrun_capabilities: [], client: nil)
      @pull_request = pull_request
      @actor = actor
      @comment_id = comment_id
      @environment = environment.to_s.strip
      @results = results.to_s.strip
      @unrun_capabilities = Array(unrun_capabilities).map { |value| value.to_s.strip }.reject(&:blank?)
      @client = client
    end

    def call
      authorize!
      validate!
      pull_request.with_lock do
        comment = report_comment
        revision = current_revision
        event = existing_event(comment, revision)
        return Result.new(event:, created: false) if event

        Result.new(event: record(comment, revision), created: true)
      end
    end

    private

    attr_reader :actor, :comment_id, :environment, :pull_request, :results, :unrun_capabilities

    def authorize!
      raise Pundit::NotAuthorizedError unless ProjectPolicy.new(actor, pull_request.project).manage_issues?
    end

    def validate!
      raise ArgumentError, "A pull request is required" unless pull_request.is_pull_request?
      raise ArgumentError, "comment_id is required" unless comment_id.present?
      raise ArgumentError, "environment is required" if environment.blank?
      raise ArgumentError, "results are required" if results.blank?
    end

    def report_comment
      comment = client.issue_comments(project.full_name, pull_request.github_number).find { |entry| entry.id.to_s == comment_id.to_s }
      raise ArgumentError, "Comment was not found on this pull request" unless comment
      raise ArgumentError, "Comment author is not trusted" unless project.trusted_github_user?(comment.user&.login)
      raise ArgumentError, "Paid-generated status comments cannot be recorded as operator reports" if PromptAssembly::Trust.paid_status_comment?(comment.body)

      comment
    end

    def current_revision
      revision = client.pull_request(project.full_name, pull_request.github_number)&.head&.sha
      raise ArgumentError, "Current PR revision is unavailable" if revision.blank?

      revision
    end

    def existing_event(comment, revision)
      account.account_activity_events.where(action: ACTION, subject: pull_request)
        .find_by("metadata ->> 'report_identity' = ?", self.class.identity_for(pull_request:, comment:, revision:))
    end

    def record(comment, revision)
      Audit::RecordEvent.call(
        action: ACTION,
        actor:,
        subject: pull_request,
        metadata: {
          project_id: project.id,
          pull_request_number: pull_request.github_number,
          revision: revision,
          comment_id: comment.id.to_s,
          comment_url: comment.html_url.to_s,
          comment_author: comment.user.login,
          comment_body_digest: comment_body_digest(comment),
          report_identity: self.class.identity_for(pull_request:, comment:, revision:),
          environment: environment,
          results: results,
          unrun_capabilities: unrun_capabilities
        }
      )
    end

    def comment_body_digest(comment)
      Digest::SHA256.hexdigest(comment.body.to_s)
    end

    def account = project.account
    def client = @client || project.client
    def project = pull_request.project
  end
end
