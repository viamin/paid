# frozen_string_literal: true

require_relative "../rspec_impact"

module Paid
  module RspecImpact
    module_function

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
        %w[candidate_sha pr_head_sha base_sha policy_sha].all? { |key| context[key].is_a?(String) && context[key].match?(/\A[0-9a-f]{40}\z/) } &&
        context["base_sha"] == context["policy_sha"] &&
        %w[run_id attempt pr_number].all? { |key| context[key].is_a?(String) && context[key].match?(/\A[1-9][0-9]{0,19}\z/) }
    end
  end
end
