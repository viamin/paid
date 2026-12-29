# frozen_string_literal: true

require_relative "../rspec_impact"

module Paid
  module RspecImpact
    module_function

    # @spec TEST-SUITE-042 TEST-SUITE-049
    def collection_enabled?(env = ENV)
      return false if env["PAID_TIA_DISABLED"] == "true" || env["RSPEC_IMPACT_DISABLED"] == "1"
      return false unless env["GITHUB_EVENT_NAME"] == "push" && env["GITHUB_REF"] == "refs/heads/main"
      return true if env["PAID_TIA_SHADOW_ENABLED"] == "true"

      sha = env["GITHUB_SHA"]
      sha.is_a?(String) && sha.match?(/\A[0-9a-f]{40}\z/) && env["PAID_TIA_BOOTSTRAP_SHA"] == sha
    end

    def ci_context(env = ENV, root: nil)
      context = { "event_name" => env["GITHUB_EVENT_NAME"], "candidate_sha" => env["GITHUB_SHA"],
        "pr_head_sha" => env["PR_HEAD_SHA"], "base_sha" => env["PR_BASE_SHA"], "base_ref" => env["PR_BASE_REF"],
        "policy_sha" => env["PR_BASE_SHA"], "run_id" => env["GITHUB_RUN_ID"],
        "attempt" => env["GITHUB_RUN_ATTEMPT"], "pr_number" => env["PR_NUMBER"] }
      return context unless root && context["event_name"] == "pull_request"

      candidate = context["candidate_sha"]
      parents = candidate.is_a?(String) && candidate.match?(/\A[0-9a-f]{40}\z/) ? git(root, "show", "-s", "--format=%P", candidate).split : []
      base = parents.first if parents.size == 2 && parents.last == context["pr_head_sha"]
      context.merge("base_sha" => base, "policy_sha" => base)
    rescue Unavailable
      context.merge("base_sha" => nil, "policy_sha" => nil)
    end

    # The live default-branch tip comparison is a freshness check: planning needs
    # it because a candidate created before a default-branch advance omits those
    # changes from its selected delta, and merge authorization rechecks it later.
    # The final gate skips it because the tested merge commit is immutable.
    # @spec TEST-SUITE-047
    def current_candidate?(root:, client:, context:, require_current_base: true)
      return false unless execution_context_valid?(context)
      return false unless git(root, "rev-parse", "HEAD").strip == context["candidate_sha"]
      return false unless git(root, "show", "-s", "--format=%P", context.fetch("candidate_sha")).split == context.values_at("base_sha", "pr_head_sha")

      branch = client.repository.fetch("default_branch")
      return false unless context["base_ref"] == branch
      return false if require_current_base && client.head(branch) != context["base_sha"]

      pull_request = client.pull_request(context.fetch("pr_number"))
      pull_request.dig("head", "sha") == context["pr_head_sha"] && pull_request.dig("base", "ref") == branch
    end

    # Consumes the preflight plan after its artifact digest is verified.
    # @spec TEST-SUITE-047 TEST-SUITE-048
    def execution(root:, count:, index:, plan:, context:)
      full = { "scope" => "full", "spec_files" => RspecShards.select(root:, count:, index:) }
      return full.merge("reason" => "disabled") if disabled? || ENV["PAID_TIA_SELECTIVE_ENABLED"] != "true"

      check(plan.is_a?(Hash) && plan["status"] == "selected" && plan["execution_scope"] == "selected" &&
        plan["full_verification_required"] == false && plan["rollout_blockers"] == [], "selection_not_authorized")
      check(execution_context_valid?(context), "candidate_context_mismatch")
      check(plan["context"].is_a?(Hash) && context.all? { |key, value| plan["context"][key] == value }, "candidate_context_mismatch")
      inventory = RspecShards.partition(root:, count:).flatten.sort
      check(plan["scope"] == inventory, "scope_mismatch")
      selected = plan["spec_files"]
      check(selected.is_a?(Array) && selected.all? { |path| path.is_a?(String) && inventory.include?(path) } &&
        selected.uniq == selected, "invalid_selection")

      { "scope" => "selected", "spec_files" => full.fetch("spec_files") & selected, "context" => context }
    rescue Unavailable => error
      full.merge("reason" => error.message)
    end

    def execution_context_valid?(context)
      context.is_a?(Hash) && context["event_name"] == "pull_request" &&
        context["base_ref"].is_a?(String) && !context["base_ref"].empty? &&
        %w[candidate_sha pr_head_sha base_sha policy_sha].all? { |key| context[key].is_a?(String) && context[key].match?(/\A[0-9a-f]{40}\z/) } &&
        context["base_sha"] == context["policy_sha"] &&
        %w[run_id attempt pr_number].all? { |key| context[key].is_a?(String) && context[key].match?(/\A[1-9][0-9]{0,19}\z/) }
    end

    # @spec TEST-SUITE-058
    def execution_shard_count(root:, plan:, context:, requested:)
      return SHARDS unless execution_context_valid?(context)
      return SHARDS unless execution(root:, count: SHARDS, index: 0, plan:, context:).fetch("scope") == "selected"

      value = requested.to_s
      return 1 if value.empty?

      value.match?(/\A[1-5]\z/) ? value.to_i : SHARDS
    end
  end
end
