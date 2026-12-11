# frozen_string_literal: true

# Renews managed account credentials and legacy host-forwarded Claude auth.
class ClaudeCredentialKeepWarmJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

queue_as :within_30_seconds

  good_job_control_concurrency_with(
    total_limit: 1,
    enqueue_limit: 1,
    key: "claude_credential_keep_warm"
  )

  def perform
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    unless claude_refresh_exchange_supported?
      Rails.logger.info(
        message: "claude_credential.keep_warm.exchange_unsupported",
        note: "viamin/agent-harness#265 not yet available; keep-warm exchange skipped"
      )
      return
    end

    refresh_managed_credentials

    provision = Containers::Provision.new(credential_maintenance: true)
    result = provision.keep_warm_claude_credentials!

    duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000).round
    Rails.logger.info(
      message: "claude_credential.keep_warm.#{result[:reason]}",
      refreshed: result[:refreshed],
      duration_ms: duration_ms
    )
  end

  private

  # @spec SUBSCRIPTION-RUNNER-AUTH-019
  def refresh_managed_credentials
    account_ids = TenantContext.with_system_access do
      RunnerCredential.for_runner("claude").where(auth_kind: "oauth_token", revoked_at: nil, long_lived: false)
        .distinct.pluck(:account_id)
    end
    account_ids.each do |account_id|
      account = TenantContext.with_system_access { Account.find_by(id: account_id) }
      next unless account

      TenantContext.with(account) do
        account.runner_credentials.for_runner("claude")
          .where(auth_kind: "oauth_token", revoked_at: nil, long_lived: false).find_each do |credential|
          refresh_managed_credential(credential)
        end
      end
    end
  end

  def refresh_managed_credential(credential)
    outcome = Runners::ManagedCredentialLifecycle.refresh_if_near_expiry!(credential, runner_key: "claude")
    Rails.logger.info(message: "claude_credential.keep_warm.managed", credential_id: credential.id,
      account_id: credential.account_id, outcome: outcome)
  rescue ActiveRecord::Encryption::Errors::Decryption => error
    Rails.logger.warn(message: "claude_credential.keep_warm.unreadable", credential_id: credential.id,
      account_id: credential.account_id, error_class: error.class.name)
  end

  def claude_refresh_exchange_supported?
    AgentHarness::Authentication.respond_to?(:exchange_refresh_token) &&
      AgentHarness::Authentication.respond_to?(:exchange_refresh_token_supported?) &&
      AgentHarness::Authentication.exchange_refresh_token_supported?(:claude)
  end
end
