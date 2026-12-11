# frozen_string_literal: true

module Api
  # Materializes selected runner auth for a short-lived text executor.
  class StandaloneTextCredentialsController < ActionController::API
    around_action :with_tenant_context
    before_action :authenticate_identity!

    def show # @spec LLM-ROUTING-003 LLM-ROUTING-005 LLM-ROUTING-006
      response.set_header("Cache-Control", "no-store")
      return render_api_key if runner.api_key?

      render_subscription
    end

    private

    attr_reader :account, :identity, :runner

    def render_api_key
      secret = runner.effective_api_secret
      return render json: { error: "API credential is unavailable" }, status: :service_unavailable if secret.blank?

      render json: { env: identity.fetch(:env_keys, []).index_with { secret }, files: {} }
    end

    def render_subscription # @spec LLM-ROUTING-005 LLM-ROUTING-011 SUBSCRIPTION-RUNNER-AUTH-005 SUBSCRIPTION-RUNNER-AUTH-006
      credential = credential_for_identity
      return render json: { error: "Managed subscription credential is unavailable" }, status: :service_unavailable unless credential

      return render_unready_subscription unless credential_generation_matches?(credential) && refresh_managed_credential!(credential)

      materialization = Runners::SubscriptionAuthProviders.for_runner(runner.runner_key)&.materialize(secret: credential.token)
      return render json: { error: "Managed subscription credential cannot be materialized" }, status: :unprocessable_entity unless materialization&.supported?

      credential.update_column(:last_used_at, Time.current)
      payload = { env: materialization.env, files: materialization.files }
      if runner.runner_key == "codex" && identity[:materialization_id]
        payload[:materialization_receipt] = Containers::StandaloneTextCredential.materialization_receipt(identity: identity, credential: credential)
      end
      render json: payload
    end

    def credential_generation_matches?(credential)
      return true unless %w[claude codex].include?(runner.runner_key) && identity[:credential_id]

      credential.updated_at.iso8601(6) == identity[:credential_generation]
    end

    def refresh_managed_credential!(credential)
      readiness = Runners::ManagedCredentialLifecycle.readiness(credential, runner_key: runner.runner_key)
      if runner.runner_key == "claude" && identity[:credential_id]
        return readiness == :fresh && credential.updated_at.iso8601(6) == identity[:credential_generation]
      end
      return true if readiness == :fresh
      return false unless readiness == :refreshable

      outcome = Runners::ManagedCredentialLifecycle.refresh_if_near_expiry!(credential, runner_key: runner.runner_key, provision: true)
      return true if outcome == :refreshed

      Runners::ManagedCredentialLifecycle.readiness(credential.reload, runner_key: runner.runner_key) == :fresh
    end

    def credential_for_identity
      return Runners::ManagedCredentialLifecycle.credential_for(account:, runner_key: runner.runner_key) unless identity.key?(:credential_id)

      account.runner_credentials.where(id: identity[:credential_id], revoked_at: nil, auth_kind: "oauth_token")
        .for_runner(runner.runner_key).first
    end

    def render_unready_subscription
      message = runner.runner_key == "claude" ? "Managed Claude credential renewal is unavailable" :
        "Managed subscription credential requires reconnecting"
      render json: { error: message }, status: :service_unavailable
    end

    def with_tenant_context
      previous_account = Current.account
      previous_bypass = TenantContext.bypass_enabled?
      TenantContext.clear!
      yield
    ensure
      TenantContext.restore!(account: previous_account, bypass: previous_bypass)
    end

    def authenticate_identity!
      @identity = Containers::StandaloneTextCredential.verify(bearer_token)
      return reject_identity unless identity

      TenantContext.with_system_access do
        @account = Account.find_by(id: identity[:account_id])
        @runner = Runner.kept_only.joins(:user)
          .find_by(id: identity[:runner_id], users: { account_id: @account&.id })
      end
      return reject_identity unless @account && @runner

      TenantContext.apply!(@account)
    end

    def bearer_token
      request.authorization.to_s.delete_prefix("Bearer ").presence
    end

    def reject_identity
      render json: { error: "Invalid standalone text credential" }, status: :forbidden
    end
  end
end
