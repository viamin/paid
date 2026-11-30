# frozen_string_literal: true

require_relative "baseline"
require_relative "ruby_inputs"

module Paid
  module RspecImpact
    class Plan
      def initialize(root:, client:, candidate:, context: {})
        @root, @client, @candidate, @context = root, client, RspecImpact.revision(candidate), context
      end

      # @spec TEST-SUITE-034 TEST-SUITE-035 TEST-SUITE-036 TEST-SUITE-038
      def call
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @scope = RspecImpact.inventory(@root, @candidate)
        return fallback("disabled") if RspecImpact.disabled?

        branch = @client.repository.fetch("default_branch")
        @policy_sha = RspecImpact.revision(@client.head(branch))
        ensure_commit(@policy_sha)
        if RspecImpact.git(@root, "rev-parse", "--is-shallow-repository").strip == "true"
          RspecImpact.git(@root, "fetch", "--no-tags", "--unshallow", "origin")
        end
        @policy = Policy.new(JSON.parse(RspecImpact.git(@root, "show", "#{@policy_sha}:#{POLICY_PATH}")))
        return fallback("disabled") unless @policy.enabled?

        result = Dir.mktmpdir("paid-impact-baseline") do |directory|
          baseline = Baseline.new(root: @root, client: @client, policy: @policy, policy_sha: @policy_sha)
          manifest, paths = baseline.fetch(directory: directory)
          @baseline_sha = manifest.fetch("source_sha")
          RspecImpact.git(@root, "merge-base", "--is-ancestor", @baseline_sha, @candidate)
          evidence = baseline.validate_maps(manifest, paths).except(:source_sha)
          require "crystalball/ci"
          prediction = Crystalball::CI::Prediction.call(repository: @root, baseline_sha: @baseline_sha,
            candidate_sha: @candidate, evidence: evidence.merge(map_paths: paths, max_age_seconds: @policy.age))
          @raw = prediction.transform_keys(&:to_s)
          return fallback("conservative_input", @raw) if @policy.conservative?(prediction.fetch(:changed_paths))
          return fallback(prediction.fetch(:reasons).first || "prediction_unavailable", @raw) unless prediction.fetch(:status) == "selected"
          ruby_reason = RubyInputs.fallback_reason(root: @root, revisions: [ @baseline_sha, @candidate ], paths: prediction.fetch(:changed_paths))
          return fallback(ruby_reason, @raw) if ruby_reason

          if @policy.selective?
            return fallback("selective_disabled", @raw) unless ENV["PAID_TIA_SELECTIVE_ENABLED"] == "true"
            return fallback("candidate_context_mismatch", @raw) unless selective_context?(branch)
          end

          @raw.merge("spec_files" => (prediction.fetch(:spec_files) + @policy.always_run(@scope)).uniq.sort,
            "scope" => @scope, "manifest" => manifest, "raw_prediction" => @raw,
            "execution_scope" => @policy.selective? ? "selected" : "full")
        end
        result
      rescue StandardError => error
        fallback(error.is_a?(Unavailable) ? error.message : "evidence_unavailable")
      ensure
        if defined?(started) && started
          result ||= @last_fallback
          if result
            result["planning_seconds"] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
            result["context"] = @context.merge("candidate_sha" => @candidate, "policy_sha" => @policy_sha)
            selected = result["execution_scope"] == "selected"
            result["full_verification_required"] = !selected
            result["selection_fraction"] = @scope.to_a.empty? ? 1.0 : result.fetch("spec_files").size.fdiv(@scope.size)
            result["rollout_blockers"] = selected ? [] : [ "shadow_only", "main_recovery_acceptance_required" ]
            result["rollout_blockers"] << "source_inspection_audit_incomplete" unless @policy&.data&.fetch("source_inspection_audit_complete", false)
          end
        end
      end

      private

      def selective_context?(branch)
        return false unless @context["event_name"] == "pull_request"
        return false unless %w[pr_number run_id attempt].all? { |key| @context[key].is_a?(String) && @context[key].match?(/\A[1-9][0-9]{0,19}\z/) }
        return false unless @context["base_sha"] == @policy_sha && @baseline_sha == @policy_sha && @client.head(branch) == @policy_sha

        head = @context["pr_head_sha"]
        return false unless head.is_a?(String) && head.match?(/\A[0-9a-f]{40}\z/)
        return false unless RspecImpact.git(@root, "show", "-s", "--format=%P", @candidate).split == [ @policy_sha, head ]

        pull_request = @client.pull_request(@context.fetch("pr_number"))
        pull_request.dig("head", "sha") == head && pull_request.dig("base", "sha") == @policy_sha
      end

      def fallback(reason, raw = @raw)
        @last_fallback = { "status" => "fallback", "reasons" => [ reason ], "spec_files" => @scope || [],
          "scope" => @scope || [], "baseline_sha" => @baseline_sha, "raw_prediction" => raw, "execution_scope" => "full" }
      end

      def ensure_commit(sha)
        RspecImpact.git(@root, "cat-file", "-e", "#{sha}^{commit}")
      rescue Unavailable
        RspecImpact.git(@root, "fetch", "--no-tags", "origin", sha)
      end
    end
  end
end
