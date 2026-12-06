# frozen_string_literal: true

# Development-only scheduled scan of the PgHero Overview. Collects every
# addressable finding category through PgHero's Ruby methods and files
# deduplicated tracking issues in each account's self repository. Database
# and collector failures propagate so GoodJob records a failed check;
# GitHub failures retry a bounded number of times before surfacing. The
# manual rake entry point (`bin/rails development:pg_hero_overview_scan`)
# performs this job so verification uses the same path.
#
# @spec RAILS-CONTROL-PLANE-025 RAILS-CONTROL-PLANE-026 RAILS-CONTROL-PLANE-029
class PgHeroOverviewScanJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

  queue_as :maintenance
  self.perform_timeout = 300
  MAX_CONTINUATIONS = 10
  class PublicationIncomplete < StandardError; end

  # One scan at a time: state rows and GitHub issue writes are idempotent,
  # but overlapping scans double the GitHub traffic and race the persistence
  # counters.
  good_job_control_concurrency_with(
    perform_limit: 1,
    enqueue_limit: 1,
    key: "pghero_overview_scan"
  )

  retry_on GithubClient::Error, wait: :polynomially_longer, attempts: 4

  # @spec RAILS-CONTROL-PLANE-042
  def perform(dry_run: false, publication_only: false, continuation_attempt: 0, project_progress: {})
    return unless Rails.env.development?

    results = []
    TenantContext.with_system_access do
      Account.find_each do |account|
        TenantContext.with(account) do
          project = self_repo_project(account)
          next unless project
          key = project.id.to_s
          next if project_progress[key] == "complete"

          scanner = Development::PgHeroOverview::Scan.new(project: project, dry_run: dry_run)
          resume = publication_only || project_progress[key] == "publication"
          project_progress[key] = "publication"
          result = resume ? scanner.call(publication_only: true) : scanner.call
          results << result
          project_progress[key] = "complete" if result.pending_repairs.zero?
        end
      end
    end
    if !dry_run && results.any? { |result| result.pending_repairs.positive? }
      continue_publication(continuation_attempt, publication_only: publication_only, project_progress: project_progress)
    end
    results
  rescue => error
    if error.is_a?(GithubClient::Error) && !dry_run
      # Recollection would count a single observation twice after publication failed.
      self.arguments = [ Hash.ruby2_keywords_hash(publication_only: publication_only,
        continuation_attempt: continuation_attempt, project_progress: project_progress) ]
    elsif perform_timeout?(error) && !dry_run && continuation_attempt < MAX_CONTINUATIONS
      continue_publication(continuation_attempt, publication_only: publication_only, project_progress: project_progress)
    end
    raise
  end

  private

  def perform_timeout?(error)
    while error
      return true if error.is_a?(ApplicationJob::PerformTimeoutError)

      error = error.cause
    end
    false
  end

  def continue_publication(attempt, publication_only:, project_progress:)
    raise PublicationIncomplete, "PgHero publication continuation limit reached" if attempt >= MAX_CONTINUATIONS

    self.class.set(wait: 1.minute).perform_later(publication_only: publication_only,
      continuation_attempt: attempt + 1, project_progress: project_progress)
  end

  def self_repo_project(account)
    repo_full_name = account.tenant_setting&.self_repo_full_name.presence || ENV["PAID_REPO_FULL_NAME"]
    return if repo_full_name.blank?

    owner, repo = repo_full_name.split("/", 2)
    project = account.projects.find_by("LOWER(owner) = ? AND LOWER(repo) = ?", owner&.downcase, repo&.downcase)
    return unless project&.github_credential_present?

    project
  end
end
