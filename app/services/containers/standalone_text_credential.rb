# frozen_string_literal: true

module Containers
  # Issues a short-lived identity for one runner's managed subscription material.
  class StandaloneTextCredential
    PURPOSE = "standalone-text-credential"
    MATERIALIZATION_PURPOSE = "standalone-text-materialization"
    MATERIALIZATION_PATH = "/home/agent/.paid-standalone-credential"

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    def self.issue(account:, runner:, expires_in:, env_keys: [], credential: nil, materialization_id: nil)
      identity = { account_id: account.id, runner_id: runner.id, env_keys: env_keys }
      if credential
        identity.merge!(credential_id: credential.id, credential_generation: credential.updated_at.iso8601(6))
        identity[:materialization_id] = materialization_id if materialization_id
      end
      verifier.generate(identity, expires_in: expires_in, purpose: PURPOSE)
    end

    def self.verify(token)
      verifier.verified(token, purpose: PURPOSE)&.symbolize_keys
    end

    def self.materialization_receipt(identity:, credential:)
      claims = identity.slice(:account_id, :runner_id, :materialization_id)
        .merge(credential_id: credential.id, credential_generation: credential.updated_at.iso8601(6))
      { path: MATERIALIZATION_PATH, content: verifier.generate(claims, purpose: MATERIALIZATION_PURPOSE) }
    end

    def self.verify_materialization(token)
      verifier.verified(token, purpose: MATERIALIZATION_PURPOSE)&.symbolize_keys
    end

    def self.verifier
      Rails.application.message_verifier(PURPOSE)
    end
    private_class_method :verifier
  end
end
