# frozen_string_literal: true

module PullRequests
  # The token budget of a pull request: the automatic-run usage recorded
  # against it, measured against the effective per-PR limit. The effective
  # limit includes any owner-granted allowance, so the budget reflects what
  # the pull request may still spend rather than the project cap alone.
  #
  # The scanner, the execution quality gate and the escalation activity all
  # measure the same budget, so they share one computation: a decision made
  # against one budget cannot be revalidated against another.
  #
  # @spec PR-ESCALATION-007 @spec PR-ESCALATION-034
  class TokenBudget
    def self.call(project:, pr_number:, issue: nil)
      used = AgentRun.pr_auto_continue_tokens_used(project: project, issue: issue, pr_number: pr_number)
      limit = issue&.pr_auto_continue_token_limit_effective_limit(project.max_pr_auto_continue_tokens) ||
        project.max_pr_auto_continue_tokens.to_i

      {
        used: used,
        limit: limit,
        remaining: [ limit - used, 0 ].max,
        reason: "PR auto-continue token limit reached (#{used.to_i}/#{limit.to_i} recorded tokens)"
      }
    end

    # Whether the recorded usage has reached the effective limit.
    def self.breached?(budget)
      budget[:used].to_i >= budget[:limit].to_i
    end
  end
end
