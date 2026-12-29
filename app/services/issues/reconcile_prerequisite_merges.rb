# frozen_string_literal: true

module Issues
  # Historical prerequisites are outside the incremental issue-list window.
  # @spec GITHUB-SYNC-022
  class ReconcilePrerequisiteMerges
    BATCH_SIZE = 50
    RETRY_INTERVAL = 1.hour
    TIME_BUDGET_SECONDS = 10

    def self.call(project:, client:, &block)
      new(project:, client:).call(&block)
    end

    def initialize(project:, client:)
      @project = project
      @client = client
    end

    def call
      merged = []
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + TIME_BUDGET_SECONDS
      candidates.each do |target|
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        yield target if block_given?
        merged << target if reconcile(target)
      end
      merged.size
    ensure
      refresh_dependents(merged) if merged&.any?
    end

    private

    attr_reader :project, :client

    def active_edges
      IssueDependency.joins(issue: :project)
        .where(projects: { account_id: project.account_id, active: true }, issues: { github_state: "open" })
    end

    def external_edges
      return active_edges.none if project.upstream_pr_target?

      active_edges.where(depends_on_owner: project.owner.downcase, depends_on_repo: project.repo.downcase)
    end

    def candidates
      targets = project.issues.where(is_pull_request: true, github_state: "closed",
        source: [ Issue::GITHUB_SOURCE, Issue::UPSTREAM_PULL_REQUEST_SOURCE ])
        .where.not(pr_review_phase: "merged")
        .where("prerequisite_merge_checked_at IS NULL OR prerequisite_merge_checked_at <= ?", RETRY_INTERVAL.ago)
      targets.where(id: active_edges.excluding_parent_references.select(:depends_on_issue_id))
        .or(targets.where(github_number: external_edges.select(:depends_on_number)))
        .order(Arel.sql("prerequisite_merge_checked_at ASC NULLS FIRST"), :id).limit(BATCH_SIZE)
    end

    def reconcile(target)
      target.with_lock do
        return false if target.pr_review_phase == "merged" || target.github_state != "closed"
        return false if target.prerequisite_merge_checked_at && target.prerequisite_merge_checked_at > RETRY_INTERVAL.ago
        observe(target)
      end
    end

    def observe(target)
      raise GithubClient::RateLimitError if client.rate_limit_remaining! < 10

      repository = repository_for(target)
      payload = client.pull_request(repository, target.github_number) if repository.present?
      outcome = observation_outcome(target, payload, repository)
      merged = outcome == "merged"
      if merged
        target.update!(pr_review_phase: "merged")
        CloseoutVerifications::ObserveMerge.call(source_pr: target, merge_commit_sha: payload.merge_commit_sha)
        PartialCloseouts::ExternalPrerequisites.call(target)
      end
      record_attempt(target, outcome)
      merged
    rescue GithubClient::RateLimitError
      raise
    rescue Octokit::TooManyRequests
      raise GithubClient::RateLimitError
    rescue GithubClient::Error, Octokit::Error => error
      record_attempt(target, "unavailable", error_class: error.class.name)
      false
    end

    def repository_for(target)
      return project.upstream_full_name if target.source == Issue::UPSTREAM_PULL_REQUEST_SOURCE

      project.issue_target_repository
    end

    def observation_outcome(target, payload, repository)
      return "unavailable" unless payload && repository.present?
      return "identity_conflict" unless payload.number == target.github_number &&
        payload.dig(:base, :repo, :full_name).to_s.casecmp?(repository) &&
        matching_url?(target, payload.html_url, repository)
      return "unmerged" unless payload.state == "closed" && payload.merged == true
      return "merge_evidence_incomplete" unless payload.merged_at.present? &&
        payload.merge_commit_sha.to_s.match?(/\A[0-9a-f]{40}\z/i)
      return "revision_conflict" if target.merged_commit_sha.present? && target.merged_commit_sha != payload.merge_commit_sha

      "merged"
    end

    def matching_url?(target, url, repository)
      uri = URI.parse(url.to_s)
      uri.is_a?(URI::HTTPS) && uri.host.present? &&
        uri.path.casecmp?("/#{repository}/pull/#{target.github_number}") &&
        (target.github_html_url.blank? || target.github_html_url.casecmp?(url))
    rescue URI::InvalidURIError
      false
    end

    def record_attempt(target, outcome, **details)
      target.update_columns(prerequisite_merge_checked_at: Time.current)
      Rails.logger.info(message: "github_sync.prerequisite_merge_observed", project_id: project.id,
        issue_id: target.id, github_number: target.github_number, repository: repository_for(target), outcome:, **details)
    end

    def refresh_dependents(targets)
      edges = active_edges.where(depends_on_issue_id: targets.map(&:id))
        .or(external_edges.where(depends_on_number: targets.map(&:github_number)))
      Project.where(id: edges.select("issues.project_id")).find_each do |dependent_project|
        StalledCloseoutProjection.enqueue(dependent_project)
      end
    end
  end
end
