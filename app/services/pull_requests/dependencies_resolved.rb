# frozen_string_literal: true

module PullRequests
  # Resolves whether every dependency declared on a pull request's issue is
  # satisfied. Shared by the PR scan (Activities::ScanPaidPrsActivity) and
  # the awaiting_approval escalation re-validation
  # (PullRequests::BlockedOnlyOnApproval) so both sides apply the same
  # dependency gate — extracting a duplicate copy would let the two drift
  # on the next dependency-parsing change.
  #
  # Returns false on any transient API failure that prevents verification,
  # and conservatively when a cross-repo dependency is not tracked by the
  # same account.
  class DependenciesResolved
    def self.call(collector:, project:, issue:, logger: Rails.logger)
      new(collector:, project:, issue:, logger:).call
    end

    def initialize(collector:, project:, issue:, logger:)
      @collector = collector
      @project = project
      @issue = issue
      @logger = logger
    end

    def call # @spec DEPENDENCY-DECLARATIONS-005, DEPENDENCY-DECLARATIONS-010, AUTO-MERGE-010
      local_deps, cross_deps = Issues::ParseDependencies.extract(
        body: @issue.body,
        comments: @collector.dependency_comment_bodies(issue: @issue),
        current_issue_number: @issue.github_number,
        dependency_heading: ProjectConventions::IssueDependencies.heading(project: @project)
      )
      requirements = Issues::ParseDependencies.extract_requirements(
        body: @issue.body,
        comments: @collector.dependency_comment_bodies(issue: @issue),
        current_issue_number: @issue.github_number,
        dependency_heading: ProjectConventions::IssueDependencies.heading(project: @project)
      )

      unless Issues::DependencyBlock.call(@issue.body).present
        existing = if @issue.respond_to?(:issue_dependencies)
          @issue.issue_dependencies.exists?
        elsif @project.respond_to?(:issues)
          @project.issues.where(github_number: @issue.github_number, is_pull_request: true).joins(:issue_dependencies).exists?
        else
          false
        end
        return false if existing
      end

      return true if local_deps.empty? && cross_deps.empty?

      return false unless cross_deps.all? do |(owner, repo, number), _|
        cross_dependency_resolved?(owner:, repo:, number:, requirement: requirements.fetch(:cross).fetch([ owner, repo, number ]) { {} })
      end

      local_deps.keys.all? do |number|
        local_requirement = requirements.fetch(:local).fetch(number) { {} }
        dependency_resolved?(number:, requirement: local_requirement)
      end
    rescue GithubClient::Error, Issues::DependencyBlock::Invalid => e
      @logger.warn(
        message: "pr_review.dependency_check_failed",
        project_id: @project.id,
        pr_number: @issue.github_number,
        error: e.message
      )
      false
    end

    private

    def cross_dependency_resolved?(owner:, repo:, number:, requirement:)
      return dependency_resolved_in_mirror(owner:, repo:, number:, requirement:) if non_acceptance?(requirement)
      return @collector.dependency_resolved?(number:) if current_repository?(owner:, repo:)

      target_project = tracked_project(owner:, repo:)
      return false unless target_project

      external_collector = collector_for(target_project)
      return false unless external_collector

      external_collector.dependency_resolved?(number:)
    end

    def dependency_resolved?(number:, requirement:)
      return @collector.dependency_resolved?(number:) if !non_acceptance?(requirement)

      dependency_resolved_in_mirror(owner: @project.owner, repo: @project.repo, number:, requirement:)
    end

    def dependency_resolved_in_mirror(owner:, repo:, number:, requirement:)
      target_project = tracked_project(owner:, repo:)
      return false unless target_project

      target = target_project.issues.find_by(github_number: number)
      return false unless target

      Issues::DependencyFulfillment.call(
        dependency: IssueDependency.new(
          issue: @issue,
          depends_on_issue: target,
          declaration_milestone: requirement.fetch(:milestone, "acceptance"),
          declaration_scope: requirement[:scope],
          requires_deployment: requirement.fetch(:milestone, "acceptance") == "deployment"
        )
      )
    end

    def non_acceptance?(requirement)
      requirement.fetch(:milestone, "acceptance") != "acceptance"
    end

    def tracked_project(owner:, repo:)
      return unless @project.respond_to?(:account) && @project.account

      @project.account.projects.find_by(
        "LOWER(owner) = ? AND LOWER(repo) = ?", owner.downcase, repo.downcase
      )
    end

    def current_repository?(owner:, repo:)
      [ owner.downcase, repo.downcase ] == [ @project.owner.downcase, @project.repo.downcase ]
    end

    def collector_for(target_project)
      return @collector if target_project.id == @project.id

      client = target_project.client
      return unless client

      Automation::Signals::PullRequestCollector.new(
        providers: Automation::Signals::ProviderContext.for(target_project, client:),
        client:,
        logger: @logger
      )
    end
  end
end
