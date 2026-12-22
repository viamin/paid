# frozen_string_literal: true

require_relative "baseline"
require_relative "ruby_inputs"
require_relative "execution"
require_relative "audited_inputs"
require_relative "routing_inputs"

module Paid
  module RspecImpact
    class Plan
      def initialize(root:, client:, candidate:, context: {})
        @root, @client, @candidate, @context = root, client, RspecImpact.revision(candidate), context
      end

      # @spec TEST-SUITE-034 TEST-SUITE-035 TEST-SUITE-036 TEST-SUITE-038 TEST-SUITE-055 TEST-SUITE-057 TEST-SUITE-060 TEST-SUITE-061
      def call
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @scope = RspecImpact.inventory(@root, @candidate)
        return fallback("disabled") if RspecImpact.disabled?
        return fallback("full_verification_requested") if ENV["RSPEC_IMPACT_FORCE_FULL"] == "true"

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
          manifest, paths = baseline.fetch(directory: directory, candidate: @candidate)
          @baseline_sha = manifest.fetch("source_sha")
          evidence = baseline.validate_maps(manifest, paths).except(:source_sha)
          changed = RspecImpact.git(@root, "diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--name-only", "-z", @baseline_sha, @candidate, "--").split("\0")
          routing = RoutingInputs.paths(changed)
          known_inputs = AuditedInputs.call(root: @root, revisions: [ @baseline_sha, @candidate ], paths: changed, policy: @policy) + routing
          require "crystalball/ci"
          prediction = Crystalball::CI::Prediction.call(repository: @root, baseline_sha: @baseline_sha,
            candidate_sha: @candidate, evidence: evidence.merge(map_paths: paths, max_age_seconds: @policy.age, known_inputs: known_inputs))
          @raw = prediction.transform_keys(&:to_s)
          @raw["known_inputs"] = known_inputs - routing
          @raw["routing_inputs"] = routing
          return fallback("conservative_input", @raw) if @policy.conservative?(prediction.fetch(:changed_paths), known_inputs: known_inputs)
          return fallback(prediction.fetch(:reasons).first || "prediction_unavailable", @raw) unless prediction.fetch(:status) == "selected"
          ruby_reason = RubyInputs.fallback_reason(root: @root, revisions: [ @baseline_sha, @candidate ], paths: prediction.fetch(:changed_paths) - routing)
          return fallback(ruby_reason, @raw) if ruby_reason

          if @policy.selective?
            return fallback("selective_disabled", @raw) unless ENV["PAID_TIA_SELECTIVE_ENABLED"] == "true"
            return fallback("candidate_context_mismatch", @raw) unless selective_context?
          end

          routed = routing.empty? ? [] : RoutingInputs.consumers(root: @root, candidate: @candidate, map_paths: paths, scope: @scope)
          @raw.merge("spec_files" => (prediction.fetch(:spec_files) + routed + @policy.always_run(@scope)).uniq.sort,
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

      def selective_context?
        @context["base_sha"] == @policy_sha && RspecImpact.current_candidate?(root: @root, client: @client,
          context: @context.merge("candidate_sha" => @candidate, "policy_sha" => @policy_sha))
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
