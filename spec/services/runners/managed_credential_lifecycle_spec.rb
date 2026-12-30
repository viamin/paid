# frozen_string_literal: true

require "rails_helper"
require "timeout"
require "open3"

RSpec.describe Runners::ManagedCredentialLifecycle do # @spec SUBSCRIPTION-RUNNER-AUTH-002 SUBSCRIPTION-RUNNER-AUTH-005
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:valid_codex_auth) { file_fixture("codex_auth_valid.json").read }
  let(:managed_auth_redis) { instance_double(Redis, set: true, eval: 1) }

  before do
    allow(described_class).to receive(:managed_auth_redis).and_return(managed_auth_redis)
  end

  def create_credential(runner_key:, token:, expires_at: nil, revoked_at: nil, metadata: {})
    create(:runner_credential, account: account, created_by: user, runner_key: runner_key,
      auth_kind: "oauth_token", token: token, expires_at: expires_at, revoked_at: revoked_at,
      metadata: metadata)
  end

  def rotated_codex_auth
    payload = JSON.parse(valid_codex_auth)
    payload["tokens"]["access_token"] = "eyJrotated-access-token"
    payload["tokens"]["refresh_token"] = "v1.rotated-refresh-token"
    JSON.generate(payload)
  end

  def create_omp_credential(account:, fixture:)
    create(:runner_credential, account: account, created_by: create(:user, account: account), runner_key: "omp",
      auth_kind: "oauth_token", token: file_fixture(fixture).read, expires_at: 1.minute.from_now)
  end

  def shared_credential_lease_redis
    Class.new do
      def initialize
        @claims = {}
      end

      def set(key, value, nx:, ex:)
        return false if nx && @claims.key?(key)

        @claims[key] = value
        true
      end

      def eval(script, keys:, argv:)
        key, token = keys.first, argv.first
        return 0 unless @claims[key] == token
        return 1 if script == Runners::ManagedCredentialLifecycle::SharedManagedAuthLease::CHECK_SCRIPT
        return 1 if script == Runners::ManagedCredentialLifecycle::SharedManagedAuthLease::RENEW_SCRIPT

        @claims.delete(key)
        1
      end
    end.new
  end

  # A shared-lease Redis double whose first renewal keeps the claim and whose
  # next renewal returns 0 (the TTL expired or another worker took the key).
  # CHECK then reports loss so the owning operation fails closed mid-execution.
  def redis_lost_after_first_renewal(renewed_once:, lease_lost:)
    renewals = 0
    lost = false
    instance_double(Redis, set: true).tap do |redis|
      allow(redis).to receive(:eval) do |script, **|
        next 1 if script == described_class::SharedManagedAuthLease::RELEASE_SCRIPT
        next(lost ? 0 : 1) if script == described_class::SharedManagedAuthLease::CHECK_SCRIPT

        renewals += 1
        next(renewed_once << true) && 1 if renewals == 1

        lost = true
        lease_lost << true if renewals == 2
        0
      end
    end
  end

  def stub_blocking_omp_exchange(first_started:, second_started:, release:)
    invocation_count = 0
    allow(AgentHarness::Authentication).to receive(:exchange_refresh_token) do
      invocation = invocation_count += 1
      invocation == 1 ? first_started << true : second_started << true
      release.pop if invocation == 1
      path = File.join(ENV.fetch("CLAUDE_CONFIG_DIR"), ".credentials.json")
      payload = JSON.parse(File.read(path))
      payload.fetch("claudeAiOauth")["accessToken"] = "refreshed-#{invocation}"
      File.write(path, JSON.generate(payload))
    end
  end

  # @spec SUBSCRIPTION-RUNNER-AUTH-002
  it "reuses a Codex refresh completed by another login while waiting for the row lease" do
    credential = create_credential(runner_key: "codex", token: valid_codex_auth, expires_at: 1.minute.ago)
    waiting_login = RunnerCredential.find(credential.id)
    credential.update!(expires_at: 1.hour.from_now)
    allow(described_class).to receive(:exchange_refresh_token!)

    outcome = described_class.refresh_if_near_expiry!(waiting_login, runner_key: "codex", provision: true)

    expect(outcome).to eq(:not_needed)
    expect(described_class).not_to have_received(:exchange_refresh_token!)
  end

  describe ".persist_rotation!" do
    %w[server_refresh container_rotation_harvest].each do |source|
      # @spec SUBSCRIPTION-RUNNER-AUTH-017
      it "persists legacy login provenance after a previous #{source}" do
        credential = create_credential(runner_key: "codex", token: valid_codex_auth,
          metadata: { "source" => source })
        session = create(:login_session, account: account, created_by: user, provider: "codex",
          runner_credential: credential, status: "completed")

        result = described_class.persist_rotation!(credential, runner_key: "codex",
          raw: Base64.strict_encode64(rotated_codex_auth))

        expect(result).to be_performed
        expect(credential.reload.metadata["origin"]).to eq("runner_login")
        session.destroy!
        expect(RunnerCredential.from_runner_login).to include(credential)
      end
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009 LLM-ROUTING-005
    it "does not let an unchanged session invalidate a concurrent rotation" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth,
        metadata: { "source" => "device_code_login" })
      generation = credential.updated_at

      unchanged = described_class.persist_rotation!(credential, runner_key: "codex",
        raw: Base64.strict_encode64(valid_codex_auth), expected_updated_at: generation)
      rotated = described_class.persist_rotation!(credential, runner_key: "codex",
        raw: Base64.strict_encode64(rotated_codex_auth), expected_updated_at: generation)

      expect(unchanged.reason).to eq("no_rotated_credential")
      expect(rotated).to be_performed
      expect(credential.reload.token).to eq(rotated_codex_auth)
      expect(credential.metadata["origin"]).to eq("runner_login")
      expect(RunnerCredential.from_runner_login).to include(credential)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009 LLM-ROUTING-005
    it "rejects a concurrent session harvest after canonical credentials advance" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth)
      generation = credential.updated_at
      credential.update!(token: rotated_codex_auth)

      result = described_class.persist_rotation!(credential, runner_key: "codex",
        raw: Base64.strict_encode64(valid_codex_auth), expected_updated_at: generation)

      expect(result.reason).to eq("materialization_stale")
      expect(credential.reload.token).to eq(rotated_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009 LLM-ROUTING-005
    it "does not resurrect a credential revoked during concurrent execution" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth)
      credential.revoke!

      result = described_class.persist_rotation!(credential, runner_key: "codex",
        raw: Base64.strict_encode64(rotated_codex_auth))

      expect(result.reason).to eq("materialization_stale")
      expect(credential.reload).to be_revoked
      expect(credential.token).to eq(valid_codex_auth)
    end
  end

  describe ".rotating?" do
    it "is true only for the rotating managed runners" do
      expect(described_class.rotating?("codex")).to be(true)
      expect(described_class.rotating?("opencode")).to be(true)
      expect(described_class.rotating?("omp")).to be(true)
      expect(described_class.rotating?("claude")).to be(true)
      expect(described_class.rotating?("gemini")).to be(false)
    end
  end

  describe "managed Claude rotation" do # @spec SUBSCRIPTION-RUNNER-AUTH-022
    let(:native) do
      JSON.generate("claudeAiOauth" => { "accessToken" => "access", "refreshToken" => "refresh",
        "expiresAt" => 1.minute.ago.iso8601 })
    end
    let(:credential) { create_credential(runner_key: "claude", token: native, expires_at: 1.minute.ago) }
    let(:rotation) do
      Base64.strict_encode64(JSON.generate("claudeAiOauth" => { "accessToken" => "new-access",
        "refreshToken" => "new-refresh", "expiresAt" => 8.hours.from_now.iso8601 }))
    end

    before do
      allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:claude).and_return(true)
    end

    it "selects a recoverable expired native record" do
      expect(described_class.readiness(credential, runner_key: "claude")).to eq(:refreshable)
      expect(described_class.credential_for(account:, runner_key: "claude")).to eq(credential)
    end

    it "does not advertise malformed refresh values as recoverable" do
      payload = JSON.parse(native)
      payload.fetch("claudeAiOauth")["refreshToken"] = 123
      credential.update!(token: JSON.generate(payload))
      expect(described_class.readiness(credential, runner_key: "claude")).to eq(:missing_refresh_material)
      expect(described_class.credential_for(account:, runner_key: "claude")).to be_nil
    end

    it "persists a valid native rotation for the materialized generation" do
      result = described_class.persist_rotation!(credential, runner_key: "claude", raw: rotation,
        expected_updated_at: credential.updated_at)
      expect(result).to be_performed
      expect(ClaudeCredentials::Secret.parse(credential.reload.token).refresh_token).to eq("new-refresh")
    end

    it "does not persist a formatting-only native credential rewrite" do
      payload = JSON.parse(rotation.then { |value| Base64.strict_decode64(value) })
      credential.update!(token: JSON.pretty_generate(payload), expires_at: 8.hours.from_now)
      generation = credential.updated_at

      result = described_class.persist_rotation!(credential, runner_key: "claude",
        raw: Base64.strict_encode64(JSON.generate(payload)), expected_updated_at: generation)

      expect(result.reason).to eq("no_rotated_credential")
      expect(credential.reload.updated_at).to eq(generation)
    end

    it "preserves a newer login over a stale native harvest" do
      generation = credential.updated_at
      credential.update!(token: "new-login")
      result = described_class.persist_rotation!(credential, runner_key: "claude", raw: rotation,
        expected_updated_at: generation)
      expect(result.reason).to eq("materialization_stale")
      expect(credential.reload.token).to eq("new-login")
    end

    it "does not harvest without a bound materialization generation" do
      expect(described_class.persist_rotation!(credential, runner_key: "claude", raw: rotation).reason)
        .to eq("materialization_stale")
      expect(credential.reload.token).to eq(native)
    end

    it "bounds untrusted native-file harvest output" do
      Dir.mktmpdir do |directory|
        path = File.join(directory, "native.json")
        File.write(path, "x" * (1024 * 1024 + 1))
        command = described_class.rotation_read_command("claude")
        command[-1] = command.last.sub("/home/agent/.claude/.credentials.json", path)
        stdout, _stderr, status = Open3.capture3(*command)
        expect(status).not_to be_success
        expect(stdout).to eq("")
      end
    end

    it "never yields when another worker holds the shared credential lease" do
      allow(described_class).to receive(:managed_auth_redis).and_return(shared_credential_lease_redis)

      described_class.with_managed_auth_lease(runner_key: "claude", credential:, timeout: 0) do
        expect do
          described_class.with_managed_auth_lease(runner_key: "claude", credential:, timeout: 0) do
            raise "executed without ownership"
          end
        end.to raise_error(described_class::CredentialBusyError)
      end

      expect(described_class.with_managed_auth_lease(runner_key: "claude", credential:, timeout: 0) { :released })
        .to eq(:released)
    end

    it "makes shared lease loss observable before rotation persistence" do
      renewal_attempted = Queue.new
      redis = instance_double(Redis, set: true)
      allow(redis).to receive(:eval) do |script, **|
        next 1 if script == described_class::SharedManagedAuthLease::RELEASE_SCRIPT
        next 0 if script == described_class::SharedManagedAuthLease::CHECK_SCRIPT

        renewal_attempted << true
        0
      end
      allow(described_class).to receive(:managed_auth_redis).and_return(redis)
      stub_const("#{described_class}::CLAUDE_LEASE_RENEW_INTERVAL_SECONDS", 0)

      expect do
        described_class.with_managed_auth_lease(runner_key: "claude", credential:, timeout: 0) do |lease|
          renewal_attempted.pop
          lease.ensure_owned!
          raise "rotation persisted without ownership"
        end
      end.to raise_error(described_class::CredentialLeaseLostError)
    end

    # A lease that is healthy when execution starts but lost mid-flight (the
    # renewal thread's RENEW returns 0 after the first success) must abort the
    # owning operation before it harvests or persists a rotation under the stale
    # claim, since another worker may already hold the credential by then.
    it "aborts a long-running operation when renewal is lost mid-execution" do
      renewed_once = Queue.new
      lease_lost = Queue.new
      allow(described_class).to receive(:managed_auth_redis)
        .and_return(redis_lost_after_first_renewal(renewed_once:, lease_lost:))
      stub_const("#{described_class}::CLAUDE_LEASE_RENEW_INTERVAL_SECONDS", 0)

      expect do
        described_class.with_managed_auth_lease(runner_key: "claude", credential:, timeout: 0) do |lease|
          renewed_once.pop
          lease_lost.pop
          lease.ensure_owned!
          described_class.persist_rotation!(credential, runner_key: "claude", raw: rotation,
            expected_updated_at: credential.updated_at)
        end
      end.to raise_error(described_class::CredentialLeaseLostError)

      expect(ClaudeCredentials::Secret.parse(credential.reload.token).oauth_token).to eq("access")
    end

    it "aborts a long-running operation when lease renewal raises a Redis error" do
      renewal_failed = Queue.new
      redis = instance_double(Redis, set: true)
      allow(redis).to receive(:eval) do |script, **|
        next 1 if script == described_class::SharedManagedAuthLease::RELEASE_SCRIPT

        renewal_failed << true
        raise Redis::BaseError, "synthetic renewal failure"
      end
      allow(described_class).to receive(:managed_auth_redis).and_return(redis)
      allow(Rails.logger).to receive(:warn)
      stub_const("#{described_class}::CLAUDE_LEASE_RENEW_INTERVAL_SECONDS", 0)

      expect do
        described_class.with_managed_auth_lease(runner_key: "claude", credential:, timeout: 0) do |lease|
          renewal_failed.pop
          lease.ensure_owned!
          raise "rotation persisted without ownership"
        end
      end.to raise_error(described_class::CredentialLeaseLostError)

      warning = hash_including(message: "runners.managed_credential_lifecycle.lease_renewal_failed",
        error_class: "Redis::BaseError")
      expect(Rails.logger).to have_received(:warn).with(warning)
    end

    it "leaves ownership verification to a transferred lease receiver" do
      redis = instance_double(Redis, set: true, eval: 1)
      allow(described_class).to receive(:managed_auth_redis).and_return(redis)

      described_class.with_managed_auth_lease(runner_key: "claude", credential:, timeout: 0) do |lease|
        lease.transfer!
        lease.release!
      end

      expect(redis).not_to have_received(:eval).with(
        described_class::SharedManagedAuthLease::CHECK_SCRIPT, anything
      )
    end
  end

  describe ".near_expiry?" do
    it "uses the stored expiry" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth,
        expires_at: 5.minutes.from_now)
      expect(described_class.near_expiry?(credential, runner_key: "codex")).to be(true)
    end

    it "falls back to the expiry encoded in the token" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth, expires_at: nil)
      expect(described_class.near_expiry?(credential, runner_key: "codex")).to be(false)
    end

    it "is false without any expiry signal" do
      credential = create_credential(runner_key: "omp", token: "opaque", expires_at: nil)
      expect(described_class.near_expiry?(credential, runner_key: "omp")).to be(false)
    end
  end

  describe ".refresh_if_near_expiry!" do
    # @spec SUBSCRIPTION-RUNNER-AUTH-019
    %w[omp].each do |key|
      it "preserves a concurrent #{key} reconnect during the leased exchange" do
        original = file_fixture("claude_credentials_valid.json").read
        credential = create_credential(runner_key: key, token: original, expires_at: 1.minute.ago)
        replacement = JSON.parse(original)
        replacement.fetch("claudeAiOauth")["accessToken"] = "reconnected-token"
        replacement = JSON.generate(replacement)
        allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:claude).and_return(true)
        allow(AgentHarness::Authentication).to receive(:exchange_refresh_token) do
          RunnerCredential.find(credential.id).update!(token: replacement, expires_at: 12.hours.from_now)
          path = File.join(ENV.fetch("CLAUDE_CONFIG_DIR"), ".credentials.json")
          refreshed = JSON.parse(File.read(path))
          refreshed.fetch("claudeAiOauth")["accessToken"] = "old-login-refreshed"
          File.write(path, JSON.generate(refreshed))
        end

        outcome = described_class.refresh_if_near_expiry!(credential, runner_key: key, lease_held: true)

        expect(outcome).to eq(:refresh_failed)
        expect(credential.reload.token).to eq(replacement)
      end
    end

    it "refreshes a near-expiry Codex credential through agent-harness" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth,
        expires_at: 1.minute.from_now,
        metadata: { "source" => "device_code_login" })
      refreshed = JSON.parse(valid_codex_auth)
      refreshed["tokens"]["access_token"] = fresh_codex_access_token(account_id: refreshed.fetch("tokens").fetch("account_id"))
      stub_codex_harness_exchange(refreshed)

      outcome = described_class.refresh_if_near_expiry!(credential, runner_key: "codex", provision: true)

      expect(outcome).to eq(:refreshed)
      expect(JSON.parse(credential.reload.token)["tokens"]["access_token"]).to eq(refreshed.fetch("tokens").fetch("access_token"))
      expect(credential.metadata["origin"]).to eq("runner_login")
      expect(RunnerCredential.from_runner_login).to include(credential)
    end

    it "skips when the credential is not near expiry" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth,
        expires_at: 8.hours.from_now)
      outcome = described_class.refresh_if_near_expiry!(credential, runner_key: "codex", provision: true)

      expect(outcome).to eq(:not_needed)
    end

    it "does not touch runners without server refresh" do
      credential = create_credential(runner_key: "gemini", token: "opaque")
      outcome = described_class.refresh_if_near_expiry!(credential, runner_key: "gemini", provision: true)

      expect(outcome).to eq(:not_rotating)
    end

    it "does not refresh opaque tokens without an expiry" do
      credential = create_credential(runner_key: "claude", token: "opaque")
      outcome = described_class.refresh_if_near_expiry!(credential, runner_key: "claude", provision: true)

      expect(outcome).to eq(:not_needed)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-022
    it "classifies a shared lease acquisition failure as refresh_failed" do
      credential = create_credential(runner_key: "claude", token: file_fixture("claude_credentials_expired.json").read,
        expires_at: 1.minute.ago)
      allow(managed_auth_redis).to receive(:set).and_raise(RedisClient::CannotConnectError)

      expect(described_class.refresh_if_near_expiry!(credential, runner_key: "claude"))
        .to eq(:refresh_failed)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-022
    it "classifies a shared lease release failure as refresh_failed" do
      credential = create_credential(runner_key: "claude", token: file_fixture("claude_credentials_expired.json").read,
        expires_at: 1.minute.ago)
      allow(managed_auth_redis).to receive(:eval) do |script, **|
        raise RedisClient::CannotConnectError if script == described_class::SharedManagedAuthLease::RELEASE_SCRIPT

        1
      end
      allow(Runners::RefreshClaudeCredential).to receive(:call).and_return(true)

      expect(described_class.refresh_if_near_expiry!(credential, runner_key: "claude"))
        .to eq(:refresh_failed)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-022
    it "classifies deletion during refresh as refresh_failed" do
      credential = create_credential(runner_key: "claude", token: file_fixture("claude_credentials_expired.json").read,
        expires_at: 1.minute.ago)
      allow(credential).to receive(:reload).and_raise(ActiveRecord::RecordNotFound)

      expect(described_class.refresh_if_near_expiry!(credential, runner_key: "claude"))
        .to eq(:refresh_failed)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-006 LLM-ROUTING-011
    it "reports unsupported refresh explicitly instead of attempting a doomed exchange" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth,
        expires_at: 1.minute.from_now)
      allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:codex).and_return(false)
      allow(described_class).to receive(:exchange_refresh_token!)

      outcome = described_class.refresh_if_near_expiry!(credential, runner_key: "codex", provision: true)

      expect(outcome).to eq(:unsupported_refresh)
      expect(described_class).not_to have_received(:exchange_refresh_token!)
    end

    it "serializes OMP exchanges across different credentials" do
      first_credential = create_omp_credential(account: account, fixture: "claude_credentials_valid.json")
      second_credential = create_omp_credential(account: create(:account), fixture: "claude_credentials_expired.json")
      first_exchange_started = Queue.new
      second_exchange_started = Queue.new
      release_first_exchange = Queue.new
      stub_blocking_omp_exchange(first_started: first_exchange_started,
        second_started: second_exchange_started, release: release_first_exchange)

      threads = [ Thread.new { described_class.exchange_refresh_token!(first_credential, runner_key: "omp") } ]
      first_exchange_started.pop
      threads << Thread.new { described_class.exchange_refresh_token!(second_credential, runner_key: "omp") }

      begin
        expect { Timeout.timeout(0.2) { second_exchange_started.pop } }.to raise_error(Timeout::Error)
      ensure
        release_first_exchange.push(true)
        threads.each(&:value)
      end

      expect(JSON.parse(first_credential.reload.token).dig("claudeAiOauth", "accessToken")).to eq("refreshed-1")
      expect(JSON.parse(second_credential.reload.token).dig("claudeAiOauth", "accessToken")).to eq("refreshed-2")
    end
  end

  describe ".exchange_refresh_token!" do
    def stub_codex_refresh_native(native)
      allow(Runners::RefreshCodexCredential).to receive(:call) do |credential:, &block|
        block.call(JSON.generate(native))
      end
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects a Codex refresh response selecting a different subscription account without persisting it" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth, expires_at: 1.minute.ago)
      substituted = JSON.parse(valid_codex_auth)
      substituted["tokens"]["account_id"] = "acc_other-account"
      stub_codex_refresh_native(substituted)

      expect { described_class.exchange_refresh_token!(credential, runner_key: "codex") }
        .to raise_error(described_class::InvalidRefreshResponse, /different subscription account/)
      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects a Codex refresh response that introduces API-key billing without persisting it" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth, expires_at: 1.minute.ago)
      api_key_billed = JSON.parse(valid_codex_auth)
      api_key_billed["auth_mode"] = "api_key"
      stub_codex_refresh_native(api_key_billed)

      expect { described_class.exchange_refresh_token!(credential, runner_key: "codex") }
        .to raise_error(described_class::InvalidRefreshResponse, /API-key billing/)
      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-007 SUBSCRIPTION-RUNNER-AUTH-006
    it "routes an OpenCode refresh exchange through the shared Codex recovery contract (#5945)" do
      credential = create_credential(runner_key: "opencode", token: valid_codex_auth, expires_at: 1.minute.ago)
      refreshed = JSON.parse(valid_codex_auth)
      refreshed["tokens"]["access_token"] = fresh_codex_access_token(account_id: refreshed.fetch("tokens").fetch("account_id"))
      stub_codex_harness_exchange(refreshed)

      expect(described_class.exchange_refresh_token!(credential, runner_key: "opencode")).to be(true)

      parsed = JSON.parse(credential.reload.token)
      expect(parsed["tokens"]["access_token"]).to eq(refreshed.fetch("tokens").fetch("access_token"))
      expect(credential.metadata["storage_format"]).to eq("codex_auth_json")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002 SUBSCRIPTION-RUNNER-AUTH-007
    it "rejects an OpenCode refresh response selecting a different subscription account without persisting it" do
      credential = create_credential(runner_key: "opencode", token: valid_codex_auth, expires_at: 1.minute.ago)
      substituted = JSON.parse(valid_codex_auth)
      substituted["tokens"]["account_id"] = "acc_other-account"
      stub_codex_refresh_native(substituted)

      expect { described_class.exchange_refresh_token!(credential, runner_key: "opencode") }
        .to raise_error(described_class::InvalidRefreshResponse, /different subscription account/)
      expect(credential.reload.token).to eq(valid_codex_auth)
    end
  end

  describe ".readiness" do
    # @spec SUBSCRIPTION-RUNNER-AUTH-006 LLM-ROUTING-011
    it "keeps an expired unrevoked Codex credential with a refresh token eligible for recovery" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth,
        expires_at: 1.minute.ago)
      stub_codex_harness_exchange(JSON.parse(valid_codex_auth))

      expect(described_class.readiness(credential, runner_key: "codex")).to eq(:refreshable)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-006 LLM-ROUTING-011
    it "does not treat revoked or refresh-token-less expired credentials as recoverable" do
      revoked = create_credential(runner_key: "codex", token: valid_codex_auth,
        expires_at: 1.minute.ago, revoked_at: Time.current)
      missing_refresh = JSON.parse(valid_codex_auth).tap { |payload| payload["tokens"].delete("refresh_token") }
      expired = create_credential(runner_key: "codex", token: JSON.generate(missing_refresh),
        expires_at: 1.minute.ago)
      stub_codex_harness_exchange(JSON.parse(valid_codex_auth))

      expect(described_class.readiness(revoked, runner_key: "codex")).to eq(:revoked)
      expect(described_class.readiness(expired, runner_key: "codex")).to eq(:missing_refresh_material)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-006 LLM-ROUTING-011
    it "requires reconnection when a near-expiry managed credential lacks refresh material" do
      credential = create_credential(runner_key: "claude", token: "opaque", expires_at: 5.minutes.from_now)

      expect(described_class.readiness(credential, runner_key: "claude")).to eq(:missing_refresh_material)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-006 LLM-ROUTING-011
    it "keeps a near-expiry Codex credential usable until it expires when the harness cannot refresh it" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth, expires_at: 5.minutes.from_now)
      allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:codex).and_return(false)

      expect(described_class.readiness(credential, runner_key: "codex")).to eq(:fresh)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-006 LLM-ROUTING-011
    it "marks active near-expiry Codex credentials refreshable when the harness supports recovery" do
      credential = create_credential(runner_key: "codex", token: valid_codex_auth, expires_at: 5.minutes.from_now)

      expect(described_class.readiness(credential, runner_key: "codex")).to eq(:refreshable)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-006 LLM-ROUTING-011
    it "marks a fully expired OpenCode credential refreshable once routed through the shared Codex exchange (#5945)" do
      credential = create_credential(runner_key: "opencode", token: valid_codex_auth, expires_at: 1.minute.ago)

      expect(described_class.readiness(credential, runner_key: "opencode")).to eq(:refreshable)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-006 LLM-ROUTING-011
    it "requires reconnection for an expired OpenCode credential without a selected account identity" do
      identity_less = JSON.parse(valid_codex_auth).tap { |payload| payload["tokens"].delete("account_id") }
      credential = create_credential(runner_key: "opencode", token: JSON.generate(identity_less), expires_at: 1.minute.ago)

      expect(described_class.readiness(credential, runner_key: "opencode")).to eq(:missing_refresh_material)
    end
  end

  # Verified against the pinned agent-harness release (#5930 oauth renewal
  # coverage audit). These pin the real, unstubbed capability facts the audit
  # found rather than Paid's assumptions about ROTATING_RUNNER_KEYS, so a
  # silent agent-harness version bump that changes a provider's capability is
  # noticed here instead of only in production telemetry.
  # @spec SUBSCRIPTION-RUNNER-AUTH-018
  describe "pinned agent-harness refresh-exchange capability" do
    it "does not yet support OpenCode refresh-token exchange (tracked by #5945)" do
      expect(AgentHarness::Authentication.exchange_refresh_token_supported?(:opencode)).to be(false)
    end

    it "does not yet support Gemini refresh-token exchange (tracked by #5946, upstream viamin/agent-harness#636)" do
      expect(AgentHarness::Authentication.exchange_refresh_token_supported?(:gemini)).to be(false)
    end

    it "does not yet support Copilot refresh-token exchange (tracked by #5947)" do
      expect(AgentHarness::Authentication.exchange_refresh_token_supported?(:copilot)).to be(false)
    end

    it "supports Codex and the Claude exchange used by OMP and host-forwarded credentials" do
      expect(AgentHarness::Authentication.exchange_refresh_token_supported?(:codex)).to be(true)
      expect(AgentHarness::Authentication.exchange_refresh_token_supported?(:claude)).to be(true)
    end

    # OpenCode's own harness provider key stays api_key/unsupported (verified
    # above), but its canonical native auth state is interchangeable with
    # Codex's (identical CodexCredentials::Secret shape), so Paid's own
    # refresh_supported?/exchange_refresh_token! route it through the
    # supported :codex managed_oauth_recovery exchange instead (#5945).
    it "refreshes a near-expiry OpenCode credential through the shared Codex exchange contract (#5945)" do
      credential = create_credential(runner_key: "opencode", token: valid_codex_auth,
        expires_at: 1.minute.from_now, metadata: { "source" => "device_code_login" })
      refreshed = JSON.parse(valid_codex_auth)
      refreshed["tokens"]["access_token"] = fresh_codex_access_token(account_id: refreshed.fetch("tokens").fetch("account_id"))
      stub_codex_harness_exchange(refreshed)

      outcome = described_class.refresh_if_near_expiry!(credential, runner_key: "opencode", provision: true)

      expect(outcome).to eq(:refreshed)
      expect(JSON.parse(credential.reload.token)["tokens"]["access_token"]).to eq(refreshed.fetch("tokens").fetch("access_token"))
      expect(credential.metadata["origin"]).to eq("runner_login")
    end

    it "non-fatally fails a near-expiry OpenCode pre-run refresh without usable account identity" do
      identity_less = JSON.parse(valid_codex_auth).tap { |payload| payload["tokens"].delete("account_id") }
      credential = create_credential(runner_key: "opencode", token: JSON.generate(identity_less),
        expires_at: 1.minute.from_now)

      outcome = described_class.refresh_if_near_expiry!(credential, runner_key: "opencode", provision: true)

      expect(outcome).to eq(:refresh_failed)
      expect(credential.reload.token).to eq(JSON.generate(identity_less))
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-020
    it "requires reconnection for an expired Gemini credential instead of attempting an exchange (#5946)" do
      gemini_creds = file_fixture("gemini_oauth_creds.json").read
      credential = create_credential(runner_key: "gemini", token: gemini_creds, expires_at: 1.minute.ago)

      expect(described_class.readiness(credential, runner_key: "gemini")).to eq(:unsupported_refresh)
      expect(described_class.refresh_if_near_expiry!(credential, runner_key: "gemini", provision: true)).to eq(:not_rotating)
      expect(credential.reload.token).to eq(gemini_creds)
    end
  end

  describe ".credential_for" do
    # @spec SUBSCRIPTION-RUNNER-AUTH-006 LLM-ROUTING-011
    it "prefers an older fresh credential over a newer expired credential without refresh material" do
      fresh = create_credential(runner_key: "codex", token: valid_codex_auth, expires_at: 1.hour.from_now)
      missing_refresh = JSON.parse(valid_codex_auth).tap { |payload| payload["tokens"].delete("refresh_token") }
      create_credential(runner_key: "codex", token: JSON.generate(missing_refresh), expires_at: 1.minute.ago)
      stub_codex_harness_exchange(JSON.parse(valid_codex_auth))
      credential = described_class.credential_for(account:, runner_key: "codex")

      expect(credential).to eq(fresh)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-006 LLM-ROUTING-011
    it "ignores a newer non-OAuth credential for the same runner key" do
      managed = create_credential(runner_key: "codex", token: valid_codex_auth, expires_at: 1.hour.from_now)
      create(:runner_credential, account: account, created_by: user, runner_key: "codex",
        auth_kind: "api_key", token: "sk-newer-codex-api-key", created_at: 1.minute.from_now)

      credential = described_class.credential_for(account:, runner_key: "codex")

      expect(credential).to eq(managed)
    end
  end

  describe ".standalone_readiness" do
    # @spec SUBSCRIPTION-RUNNER-AUTH-008 LLM-ROUTING-011
    it "reports refreshable canonical Codex auth without performing a refresh" do
      create_credential(runner_key: "codex", token: valid_codex_auth, expires_at: 1.minute.ago)
      stub_codex_harness_exchange(JSON.parse(valid_codex_auth))

      expect(described_class).not_to receive(:refresh_if_near_expiry!)
      expect(described_class.standalone_readiness(account:, runner_key: "codex")).to eq(:refreshable)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-008 LLM-ROUTING-011
    it "does not let an expired unusable credential shadow a fresh canonical credential" do
      create_credential(runner_key: "codex", token: valid_codex_auth, expires_at: 1.hour.from_now)
      missing_refresh = JSON.parse(valid_codex_auth).tap { |payload| payload["tokens"].delete("refresh_token") }
      create_credential(runner_key: "codex", token: JSON.generate(missing_refresh), expires_at: 1.minute.ago)
      stub_codex_harness_exchange(JSON.parse(valid_codex_auth))

      expect(described_class.standalone_readiness(account:, runner_key: "codex")).to eq(:fresh)
    end
  end

  describe ".harvest" do
    let(:backend) { instance_double(Containers::Backends::LocalDocker) }
    let(:container) { instance_double(Docker::Container) }
    let(:credential) { create_credential(runner_key: "codex", token: valid_codex_auth) }

    def stub_rotation_read(stdout)
      allow(backend).to receive(:exec_in_container).and_return([ Array(stdout), [], 0 ])
    end

    it "persists a rotated codex auth back into the credential" do
      stub_rotation_read(Base64.strict_encode64(rotated_codex_auth))

      result = described_class.harvest(credential: credential, runner_key: "codex",
        backend: backend, container: container)

      expect(result.performed?).to be(true)
      expect(result.reason).to eq("harvested")
      parsed = JSON.parse(credential.reload.token)
      expect(parsed["tokens"]["access_token"]).to eq("eyJrotated-access-token")
      expect(credential.metadata["source"]).to eq("container_rotation_harvest")
      expect(credential.last_used_at).to be_present
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-019
    it "persists a rotated Claude native credential back into the credential" do
      credential = create_credential(runner_key: "claude", token: file_fixture("claude_credentials_valid.json").read)
      rotation = JSON.parse(credential.token)
      rotation.fetch("claudeAiOauth")["accessToken"] = "rotated-claude-access-token"
      stub_rotation_read(Base64.strict_encode64(JSON.generate(rotation)))

      result = described_class.harvest(credential: credential, runner_key: "claude",
        backend: backend, container: container, expected_updated_at: credential.updated_at)

      expect(result).to be_performed
      expect(credential.reload.token).to eq(JSON.generate(rotation))
      expect(credential.metadata).to include(
        "source" => "container_rotation_harvest",
        "storage_format" => "claude_credentials_json"
      )
    end

    it "skips without a rotated credential" do
      stub_rotation_read(nil)

      result = described_class.harvest(credential: credential, runner_key: "codex",
        backend: backend, container: container)

      expect(result.performed?).to be(false)
      expect(result.reason).to eq("no_rotated_credential")
    end

    it "does not corrupt the credential when the rotation is malformed" do
      stub_rotation_read(Base64.strict_encode64('{"tokens":{}}'))

      result = described_class.harvest(credential: credential, runner_key: "codex",
        backend: backend, container: container)

      expect(result.performed?).to be(false)
      expect(result.reason).to eq("malformed_rotated_credential")
      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    it "rejects a rotation without an access token" do
      refresh_only = JSON.parse(valid_codex_auth)
      refresh_only["tokens"].delete("access_token")
      stub_rotation_read(Base64.strict_encode64(JSON.generate(refresh_only)))

      result = described_class.harvest(credential: credential, runner_key: "codex",
        backend: backend, container: container)

      expect(result.reason).to eq("rotated_credential_missing_access_token")
      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects a rotation that changes the selected subscription account" do
      rotated = JSON.parse(valid_codex_auth)
      rotated["tokens"]["account_id"] = "acc_other-account"
      rotated["tokens"]["access_token"] = "eyJrotated-access-token"
      rotated["tokens"]["refresh_token"] = "v1.rotated-refresh-token"
      stub_rotation_read(Base64.strict_encode64(JSON.generate(rotated)))

      result = described_class.harvest(credential: credential, runner_key: "codex",
        backend: backend, container: container)

      expect(result.performed?).to be(false)
      expect(result.reason).to eq("rotated_credential_identity_mismatch")
      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects a rotation that omits the selected subscription account" do
      rotated = JSON.parse(valid_codex_auth)
      rotated["tokens"].delete("account_id")
      rotated["tokens"]["access_token"] = "eyJrotated-access-token"
      rotated["tokens"]["refresh_token"] = "v1.rotated-refresh-token"
      stub_rotation_read(Base64.strict_encode64(JSON.generate(rotated)))

      result = described_class.harvest(credential: credential, runner_key: "codex",
        backend: backend, container: container)

      expect(result.reason).to eq("rotated_credential_identity_mismatch")
      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects a rotation for a canonical credential with no account identity" do
      identity_less = JSON.parse(valid_codex_auth)
      identity_less["tokens"].delete("account_id")
      credential.update!(token: JSON.generate(identity_less))
      rotated = identity_less.deep_dup
      rotated["tokens"]["access_token"] = "eyJrotated-access-token"
      rotated["tokens"]["refresh_token"] = "v1.rotated-refresh-token"
      stub_rotation_read(Base64.strict_encode64(JSON.generate(rotated)))

      result = described_class.harvest(credential: credential, runner_key: "codex",
        backend: backend, container: container)

      expect(result).not_to be_performed
      expect(result.reason).to eq("rotated_credential_identity_mismatch")
      expect(credential.reload.token).to eq(JSON.generate(identity_less))
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects a rotation that substitutes API-key billing" do
      rotated = JSON.parse(valid_codex_auth)
      rotated["OPENAI_API_KEY"] = "sk-other-billing-key"
      rotated["tokens"]["access_token"] = "eyJrotated-access-token"
      rotated["tokens"]["refresh_token"] = "v1.rotated-refresh-token"
      stub_rotation_read(Base64.strict_encode64(JSON.generate(rotated)))

      result = described_class.harvest(credential: credential, runner_key: "codex",
        backend: backend, container: container)

      expect(result.reason).to eq("rotated_credential_billing_mismatch")
      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects a rotation that switches to auth_mode API-key billing" do
      rotated = JSON.parse(valid_codex_auth)
      rotated["auth_mode"] = "api_key"
      rotated["tokens"]["access_token"] = "eyJrotated-access-token"
      rotated["tokens"]["refresh_token"] = "v1.rotated-refresh-token"
      stub_rotation_read(Base64.strict_encode64(JSON.generate(rotated)))

      result = described_class.harvest(credential: credential, runner_key: "codex",
        backend: backend, container: container)

      expect(result.reason).to eq("rotated_credential_billing_mismatch")
      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    it "reports harvest_failed when the container exec fails" do
      allow(backend).to receive(:exec_in_container).and_return([ [], [ "boom" ], 1 ])

      result = described_class.harvest(credential: credential, runner_key: "codex",
        backend: backend, container: container)

      expect(result.performed?).to be(false)
      expect(result.reason).to eq("harvest_failed")
    end

    it "persists an opencode rotation into canonical codex auth json" do
      credential = create_credential(runner_key: "opencode", token: valid_codex_auth)
      rotation = JSON.generate("openai" => {
        "type" => "oauth", "access" => "eyJrotated-opencode-access",
        "refresh" => "v1.rotated-opencode-refresh", "expires" => 4102444800000
      })
      stub_rotation_read(Base64.strict_encode64(rotation))

      result = described_class.harvest(credential: credential, runner_key: "opencode",
        backend: backend, container: container)

      expect(result.performed?).to be(true)
      parsed = JSON.parse(credential.reload.token)
      expect(parsed["tokens"]["access_token"]).to eq("eyJrotated-opencode-access")
    end

    it "returns an unsupported result for runners without managed rotation" do
      allow(backend).to receive(:exec_in_container)
      result = described_class.harvest(credential: credential, runner_key: "gemini",
        backend: backend, container: container)

      expect(result.supported?).to be(false)
      expect(backend).not_to have_received(:exec_in_container)
    end
  end

  describe ".managed_auth_lockfile_path" do
    let(:credential) { create_credential(runner_key: "codex", token: valid_codex_auth) }

    it "keys the lease lockfile on the credential id like Containers::Provision" do
      project = create(:project, account: account, created_by: user)
      agent_run = create(:agent_run, project: project)
      provision = Containers::Provision.new(agent_run: agent_run, project: project,
        backend: instance_double(Containers::Backends::Base, identifier: "local"))
      allow(provision).to receive(:codex_managed_runner_credential).and_return(credential)

      path = described_class.managed_auth_lockfile_path(runner_key: "codex", credential: credential)

      expect(path).to eq(provision.send(:codex_managed_auth_lockfile_path))
    end

    it "separates credentials onto separate lockfiles" do
      other = create_credential(runner_key: "codex", token: valid_codex_auth)

      expect(described_class.managed_auth_lockfile_path(runner_key: "codex", credential: credential))
        .not_to eq(described_class.managed_auth_lockfile_path(runner_key: "codex", credential: other))
    end
  end

  describe ".with_managed_auth_lease" do
    let(:credential) { create_credential(runner_key: "codex", token: valid_codex_auth) }
    let(:lockfile) { described_class.managed_auth_lockfile_path(runner_key: "codex", credential: credential) }

    around do |example|
      File.delete(lockfile) if File.exist?(lockfile)
      example.run
      File.delete(lockfile) if File.exist?(lockfile)
    end

    it "serializes concurrent lease holders on the same credential" do
      intervals = []
      mutex = Mutex.new
      critical = -> {
        start_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        sleep 0.3
        mutex.synchronize { intervals << [ start_at, Process.clock_gettime(Process::CLOCK_MONOTONIC) ] }
      }

      threads = Array.new(2) do
        Thread.new do
          described_class.with_managed_auth_lease(runner_key: "codex", credential: credential,
            timeout: 10) { critical.call }
        end
      end
      threads.each(&:join)

      sorted = intervals.sort_by(&:first)
      expect(sorted.size).to eq(2)
      expect(sorted[1][0]).to be >= sorted[0][1]
    end

    it "raises when the lease lock times out" do
      File.open(lockfile, File::WRONLY | File::CREAT, 0o600) do |held|
        held.flock(File::LOCK_EX | File::LOCK_NB)

        expect {
          described_class.with_managed_auth_lease(runner_key: "codex", credential: credential,
            timeout: 0) { :ran }
        }.to raise_error(described_class::CredentialBusyError)
      end
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-006
    it "closes the lockfile when the lease lock times out" do
      file = instance_double(File, closed?: false, close: nil)
      allow(File).to receive(:open).and_return(file)
      allow(described_class).to receive(:acquire_lock_with_timeout).and_return(false)

      expect {
        described_class.with_managed_auth_lease(runner_key: "codex", credential: credential,
          timeout: 0) { :ran }
      }.to raise_error(described_class::CredentialBusyError)

      expect(file).to have_received(:close)
    end
  end
end
