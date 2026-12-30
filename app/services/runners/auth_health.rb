# frozen_string_literal: true

module Runners
  class AuthHealth
    CACHE_TTL = 20.seconds
    EXPIRING_SOON_THRESHOLD = 24.hours
    SUPPORTED_RUNNER_KEYS = %w[claude].freeze

    Result = Struct.new(
      :runner,
      :runner_key,
      :owner_name,
      :owner_email,
      :valid,
      :expires_at,
      :source,
      :error,
      keyword_init: true
    ) do
      def invalid?
        !valid
      end

      def expiring_soon?
        valid && expires_at.present? && expires_at <= Time.current + AuthHealth::EXPIRING_SOON_THRESHOLD
      end

      def status_label
        return "Invalid" if invalid?
        return "Expiring Soon" if expiring_soon?

        "Healthy"
      end

      def source_label
        source.to_s.humanize
      end
    end

    def self.call(...)
      new(...).call
    end

    def initialize(account:, use_cache: true)
      @account = account
      @use_cache = use_cache
    end

    def call
      return build_results unless use_cache?

      Rails.cache.fetch(cache_key, expires_in: CACHE_TTL) { build_results }
    end

    private

    attr_reader :account

    def build_results
      supported_subscription_runners.map do |runner|
        build_result(runner)
      end
    end

    def use_cache?
      @use_cache
    end

    def cache_key
      "runners/auth_health/managed/#{account.id}"
    end

    def supported_subscription_runners
      @supported_subscription_runners ||= Runner
        .joins(:user)
        .kept_only
        .where(users: { account_id: account.id }, auth_type: "subscription", runner_key: SUPPORTED_RUNNER_KEYS)
        .includes(:user)
        .ordered
    end

    def build_result(runner)
      status =
        if (credential = managed_credential_for(runner.runner_key))
          managed_token_status(credential)
        else
          { valid: false, source: :none, error: "Connect this runner through Runner Logins." }
        end

      Result.new(
        runner: runner.display_name,
        runner_key: runner.runner_key,
        owner_name: runner.user.name.presence || runner.user.email,
        owner_email: runner.user.email,
        valid: status.fetch(:valid),
        expires_at: status[:expires_at],
        source: status.fetch(:source),
        error: status[:error]
      )
    end

    def managed_credential_for(runner_key)
      managed_credentials_by_runner_key[runner_key.to_s]
    end

    def managed_credentials_by_runner_key
      @managed_credentials_by_runner_key ||= supported_subscription_runners
        .map(&:runner_key)
        .uniq
        .index_with do |runner_key|
          latest_managed_credential_for(runner_key)
        end
    end

    def latest_managed_credential_for(runner_key)
      Runners::ManagedCredentialLifecycle.credential_for(account: account, runner_key: runner_key) ||
        account.runner_credentials.for_runner(runner_key).where(auth_kind: "oauth_token")
          .order(created_at: :desc, id: :desc).first
    end

    def managed_token_status(credential)
      readiness = Runners::ManagedCredentialLifecycle.readiness(credential, runner_key: credential.runner_key)
      valid = %i[fresh refreshable].include?(readiness)
      {
        valid: valid,
        expires_at: credential.expires_at,
        source: :managed_token,
        error: valid ? nil : "Managed credential is unusable. Reconnect through Runner Logins."
      }
    end
  end
end
