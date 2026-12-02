# frozen_string_literal: true

module Containers
  # Issues a short-lived identity for one runner's managed subscription material.
  class StandaloneTextCredential
    PURPOSE = "standalone-text-credential"

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    def self.issue(account:, runner:, expires_in:, env_keys: [], credential: nil)
      identity = { account_id: account.id, runner_id: runner.id, env_keys: env_keys }
      if credential
        identity.merge!(credential_id: credential.id, credential_generation: credential.updated_at.iso8601(6))
      end
      verifier.generate(identity, expires_in: expires_in, purpose: PURPOSE)
    end

    def self.verify(token)
      verifier.verified(token, purpose: PURPOSE)&.symbolize_keys
    end

    def self.verifier
      Rails.application.message_verifier(PURPOSE)
    end
    private_class_method :verifier
  end
end
