# frozen_string_literal: true

module Issues
  # One typed fulfillment decision shared by persisted admission projections
  # and live PR dependency checks. Evidence is deliberately structural: a
  # semantic claim about a scope is not promoted to a release by a merged PR.
  class DependencyFulfillment
    IMPLEMENTATION_EVIDENCE = %w[agent_run github_development].freeze
    REVISION_PATTERN = /\A[0-9a-f]{40}\z/i

    def self.call(dependency:) # @spec DEPENDENCY-DECLARATIONS-015
      new(dependency:).call
    end

    def initialize(dependency:)
      @dependency = dependency
    end

    def call
      return implementation? if milestone == "implementation"
      return deployment? if milestone == "deployment"

      acceptance?
    end

    private

    attr_reader :dependency

    def target
      dependency.depends_on_issue
    end

    def milestone
      dependency.declaration_milestone.presence || (dependency.requires_deployment? ? "deployment" : "acceptance")
    end

    def acceptance?
      return false unless target
      return target.github_state == "closed" && target.pr_review_phase == "merged" if target.is_pull_request?

      target.github_state != "open" || target.paid_state.in?(Issue::NON_BLOCKING_OPEN_DEPENDENCY_STATES)
    end

    def deployment?
      target&.is_pull_request? && target.github_state == "closed" &&
        target.pr_review_phase == "merged" && target.deployed_at.present?
    end

    def implementation?
      return false unless target && !target.is_pull_request?

      target.implemented_by_links.reload.includes(:pull_request).any? do |link|
        implementation_evidence?(link) && merged_revision?(link.pull_request) && same_repository?(link.pull_request) &&
          scope_matches?(link.pull_request)
      end
    end

    def implementation_evidence?(link)
      IMPLEMENTATION_EVIDENCE.include?(link.evidence)
    end

    def merged_revision?(pull_request)
      pull_request.is_pull_request? && pull_request.github_state == "closed" &&
        pull_request.pr_review_phase == "merged" && pull_request.merged_commit_sha.to_s.match?(REVISION_PATTERN)
    end

    def same_repository?(pull_request)
      pull_request.project_id == target.project_id &&
        pull_request.github_html_url.to_s.match?(%r{\Ahttps://github\.com/#{Regexp.escape(target.project.owner)}/#{Regexp.escape(target.project.repo)}/pull/}i)
    end

    def scope_matches?(pull_request)
      dependency.declaration_scope.blank? || pull_request.body.to_s.include?(dependency.declaration_scope)
    end
  end
end
