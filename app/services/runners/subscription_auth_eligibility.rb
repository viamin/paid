# frozen_string_literal: true

module Runners
  # Managed subscription auth eligibility for local and remote backends.
  # Historical host-forwarded sources cannot authorize new runs.
  class SubscriptionAuthEligibility
    # Description of the auth source resolved for a single subscription runner.
    # The provision layer builds one of these per runner from its existing
    # detection helpers; the eligibility service stays pure and testable.
    AuthSource = Struct.new(
      :runner_key,                    # "claude", "codex", "gemini", "copilot"
      :auth_mode,                     # :managed, :host_forwarded, :api_key_proxy, :none
      :credential_state,              # :active, :expired, :revoked, :refresh_failed (managed only)
      keyword_init: true
    ) do
      def managed? = auth_mode == :managed
      def api_key_proxy? = auth_mode == :api_key_proxy
      def none? = auth_mode.nil? || auth_mode == :none
    end

    Result = Struct.new(
      :eligible,          # Boolean
      :reason,            # Symbol from REASONS, or nil when eligible
      :runner_key,        # String
      :auth_mode,         # Symbol
      :message,           # Operator-safe human-readable explanation
      keyword_init: true
    ) do
      def eligible? = eligible == true
      def ineligible? = eligible == false
    end

    REASONS = %i[
      requires_host_bind_mount
      managed_auth_missing
      provider_materializer_missing
      credential_expired
      credential_refresh_failed
      remote_proxy_unreachable
      not_authenticated
    ].freeze

    MANAGED_FAILURE_STATES = %i[expired revoked refresh_failed].freeze

    class << self
      # Shared, non-mutating source resolution for admission and provisioning.
      def resolve_source(account:, runner_key:)
        return unless SubscriptionAuthProviders.for_runner(runner_key)

        source_for(runner_key: runner_key, credential: credential_for(account: account, runner_key: runner_key))
      end

      def credential_for(account:, runner_key:)
        ManagedCredentialLifecycle.credential_for(account: account, runner_key: runner_key) ||
          account.runner_credentials.where(auth_kind: "oauth_token").for_runner(runner_key)
            .order(created_at: :desc, id: :desc).first
      end

      def source_for(runner_key:, credential:)
        state = if credential
          readiness = ManagedCredentialLifecycle.readiness(credential, runner_key: runner_key)
          status = SubscriptionAuthProviders.for_runner(runner_key)&.status(secret: credential.token.to_s)
          %i[fresh refreshable].include?(readiness) && status&.materializable? ? :active : :expired
        end
        AuthSource.new(runner_key: runner_key, auth_mode: credential ? :managed : :none, credential_state: state)
      end

      def call(backend:, auth_source:, proxy_reachable: true)
        new(backend: backend, auth_source: auth_source, proxy_reachable: proxy_reachable).call
      end

      # Convenience for callers that want to assert no auth is needed at all
      # (e.g. a runner that does not use subscription auth). Always eligible.
      def eligible_for_non_subscription(backend:)
        Result.new(eligible: true, reason: nil, runner_key: nil, auth_mode: :none,
          message: "Runner does not require subscription auth on #{backend_identifier(backend)}.")
      end

      def backend_identifier(backend)
        backend.respond_to?(:identifier) ? backend.identifier : backend.to_s
      end
    end

    def initialize(backend:, auth_source:, proxy_reachable: true)
      @backend = backend
      @auth_source = auth_source
      @proxy_reachable = proxy_reachable
    end

    def call
      return not_authenticated if auth_source.none?

      case auth_source.auth_mode
      when :managed then evaluate_managed
      when :api_key_proxy then evaluate_api_key_proxy
      else not_authenticated
      end
    end

    private

    attr_reader :backend, :auth_source, :proxy_reachable

    # @spec SUBSCRIPTION-RUNNER-AUTH-001 SUBSCRIPTION-RUNNER-AUTH-023
    def evaluate_managed
      return credential_failure if managed_credential_failed?

      materializer = SubscriptionAuthMaterializers.for_runner(auth_source.runner_key)
      if materializer && (backend.supports_host_paths? || materializer.remote_safe?)
        eligible(auth_mode: :managed,
          message: "Managed #{auth_source.runner_key} credential is supported " \
                   "on #{backend_identifier}.")
      else
        ineligible(:provider_materializer_missing,
          message: "#{label} has a managed credential but no remote-safe " \
                   "materializer is registered for #{backend_identifier}. " \
                   "A supported managed provider adapter is required.")
      end
    end

    def evaluate_api_key_proxy
      return eligible(auth_mode: :api_key_proxy,
        message: "#{label} API-key/proxy auth is eligible on #{backend_identifier} " \
                 "when the proxy is reachable.") if proxy_reachable

      ineligible(:remote_proxy_unreachable,
        message: "#{label} API-key/proxy auth requires a reachable Paid proxy, but " \
                 "backend #{backend_identifier} cannot reach the configured proxy URL.")
    end

    def not_authenticated
      ineligible(:managed_auth_missing,
        message: "#{label} requires a managed credential on #{backend_identifier}. Reconnect through Runner Logins.")
    end

    def credential_failure
      state = auth_source.credential_state
      reason = state == :refresh_failed ? :credential_refresh_failed : :credential_expired
      ineligible(reason,
        message: "#{label} managed credential is #{state} and cannot authenticate " \
                 "on #{backend_identifier}. Reconnect through Runner Logins.")
    end

    def managed_credential_failed?
      MANAGED_FAILURE_STATES.include?(auth_source.credential_state)
    end

    def eligible(auth_mode:, message:)
      Result.new(eligible: true, reason: nil, runner_key: auth_source.runner_key,
        auth_mode: auth_mode, message: message)
    end

    def ineligible(reason, message:)
      Result.new(eligible: false, reason: reason, runner_key: auth_source.runner_key,
        auth_mode: auth_source.auth_mode, message: message)
    end

    def backend_identifier
      self.class.backend_identifier(backend)
    end

    def label
      auth_source.runner_key.present? ? auth_source.runner_key.capitalize : "Runner"
    end
  end
end
