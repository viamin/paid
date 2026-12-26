# frozen_string_literal: true

module Llm
  # Reserve time for a usable alternative within the caller's existing deadline.
  # @spec FOCUSED-RUN-015 AUTO-MERGE-011
  class AssessmentFallback
    def self.call(run, timeout:)
      return {} if run.selected_runner_only?

      owner = run.project.effective_owner
      settings = owner&.settings
      return {} unless settings&.fallback_enabled?

      primary = run.effective_runner_record
      return {} unless primary

      required_zdr = run.project.restricted? || run.external_metadata.to_h["zdr_required"] == true || primary.zero_data_retention?
      fallbacks = settings.fallback_priority_for(primary_runner: primary.routing_key, identifiers: true)
      eligible = fallbacks.select do |identifier|
        usable?(Runner.for_identifier(owner, identifier), run.project, required_zdr)
      end
      return {} if eligible.empty?

      { fallback_runner_identifiers: eligible, per_runner_timeout: timeout / 2.0 }
    end

    def self.usable?(runner, project, required_zdr)
      return false unless runner&.enabled_for_agent_runs?
      return false unless runner.effective_privacy_policy(project:, required_zdr:).eligible
      return runner.effective_api_secret.present? if runner.api_key?

      Runners::ManagedCredentialLifecycle.credential_for(account: runner.user.account, runner_key: runner.runner_key).present?
    end
    private_class_method :usable?
  end
end
