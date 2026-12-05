# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe Runners::ManagedCredentialLifecycle, :no_db do # @spec SUBSCRIPTION-RUNNER-AUTH-018
  let(:lifecycle) { described_class }
  let(:first_worker) { Class.new(lifecycle) }
  let(:second_worker) { Class.new(lifecycle) }
  let(:credential) { instance_double(RunnerCredential, id: SecureRandom.random_number(2**62)) }
  let(:key) { "managed-auth-lease:claude:#{credential.id}" }
  let(:redis) { Redis.new(url: ENV.fetch("REDIS_URL")) }

  before do
    redis.ping
    stub_const("Runners::ManagedCredentialLifecycle::CLAUDE_LEASE_TTL_SECONDS", 2)
    stub_const("Runners::ManagedCredentialLifecycle::CLAUDE_LEASE_RENEW_INTERVAL_SECONDS", 0.05)
  end

  after do
    redis.del(key)
    redis.close
    [ first_worker, second_worker ].each do |worker|
      worker.instance_variable_get(:@managed_auth_redis)&.close
    end
  end

  it "excludes another worker until the owning worker releases the credential" do
    first_worker.with_managed_auth_lease(runner_key: "claude", credential:, timeout: 0) do
      expect do
        second_worker.with_managed_auth_lease(runner_key: "claude", credential:, timeout: 0) { raise "overlapping execution" }
      end.to raise_error(lifecycle::CredentialBusyError)
    end

    expect(second_worker.with_managed_auth_lease(runner_key: "claude", credential:, timeout: 0) { :acquired })
      .to eq(:acquired)
  end

  it "extends the server-side expiry while the owner remains active" do
    first_worker.with_managed_auth_lease(runner_key: "claude", credential:, timeout: 0) do |lease|
      original_expiry = redis.call("PEXPIRETIME", key)
      Timeout.timeout(5) { sleep 0.01 until redis.call("PEXPIRETIME", key) > original_expiry }

      expect(lease.ensure_owned!).to be_nil
      expect(redis.pttl(key)).to be_positive
    end

    expect(redis.exists?(key)).to be(false)
  end

  it "reports ownership loss without deleting a replacement worker's claim" do
    expect do
      first_worker.with_managed_auth_lease(runner_key: "claude", credential:, timeout: 0) do |lease|
        redis.set(key, "replacement-owner", ex: 10)
        lease.ensure_owned!
      end
    end.to raise_error(lifecycle::CredentialLeaseLostError)

    expect(redis.get(key)).to eq("replacement-owner")
  end
end
