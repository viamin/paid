# frozen_string_literal: true

module DesignDeliveries
  # Reuses the ordinary live review/CI/dependency signal collection. The only
  # exception is the Paid owner-approval signal supplied by the bound grant;
  # repository-required GitHub reviews are still enforced by the merge API.
  # @spec AUTO-MERGE-022
  class VerifyMerge < PullRequests::BlockedOnlyOnApproval
    def call(head_sha:)
      pr_data = fetch_pull_request
      return false unless pr_data && pr_data.head_sha == head_sha
      return false if draft?(pr_data) || closed?(pr_data)

      checks = fetch_check_runs(pr_data)
      reviews = fetch_reviews
      unresolved_threads = fetch_unresolved_threads
      return false if checks.nil? || reviews.nil? || unresolved_threads.nil?

      signals = build_signals(pr_data:, checks:, reviews:, unresolved_threads:)
      Automation::Strategies::AutoMerge.new.analyze(signals, owner_reviewer_login: @project.owner_reviewer_login).eligible?
    end

    private

    def owner_approved_or_self_authored?(_reviews, _pr_data) = true

    # The owner just approved this exact head in Paid. Independent manual
    # review remains a separate configured gate, including its freshness.
    def blocking_approvals_for(reviews)
      return [] unless @project.review_method_enabled?("manual")

      reviewer = @project.review_method(:manual).reviewer_login
      approval = latest_approval_for(reviews, reviewer, trust_required: false)
      approval ? [ approval ] : []
    end
  end
end
