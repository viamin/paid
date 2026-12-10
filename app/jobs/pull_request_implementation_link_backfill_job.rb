# frozen_string_literal: true

# Bounded, idempotent deployment backfill for pull requests persisted before
# implementation-link reconciliation existed.
class PullRequestImplementationLinkBackfillJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

  BATCH_SIZE = 100

  queue_as :within_5_minutes
  retry_on GithubClient::Error, wait: :polynomially_longer, attempts: 8

  good_job_control_concurrency_with(
    total_limit: 1,
    enqueue_limit: 1,
    key: -> { "pull_request_implementation_link_backfill_#{arguments.first}" }
  )

  def perform(project_id: nil, after_id: nil) # @spec PRIORITY-LABEL-SYNC-006
    return enqueue_projects unless project_id

    project = Project.find(project_id)
    pull_requests = pull_request_batch(project, after_id:)
    pull_requests.each { |pull_request| reconcile(project, pull_request) }
    self.class.perform_later(project_id:, after_id: pull_requests.last.id) if pull_requests.size == BATCH_SIZE
  end

  private

  def enqueue_projects
    Project.active.find_each { |project| self.class.perform_later(project_id: project.id) }
  end

  def pull_request_batch(project, after_id:)
    scope = project.issues.pull_requests_only.where(github_state: "open", source: Issue::GITHUB_SOURCE)
    scope = scope.where("issues.id > ?", after_id) if after_id
    scope.order(:id).limit(BATCH_SIZE).to_a
  end

  def reconcile(project, pull_request)
    client = project.client
    return unless client

    # Persisted pull-request numbers belong to the repository the project
    # reads work items from, which is the upstream repository when the
    # project targets pull requests upstream.
    github_issue = client.issue(project.issue_target_repository, pull_request.github_number)
    Issues::UpsertFromGithub.call(project:, github_issue:)
  end

  def tenant_account
    target = arguments.first&.symbolize_keys || {}
    Project.includes(:account).find_by(id: target[:project_id])&.account
  end
end
