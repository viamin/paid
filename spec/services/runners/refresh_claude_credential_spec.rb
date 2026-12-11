# frozen_string_literal: true

require "rails_helper"

RSpec.describe Runners::RefreshClaudeCredential do # @spec SUBSCRIPTION-RUNNER-AUTH-019
  let(:refresh_service) { described_class }
  let(:service) { refresh_service.new(credential) }
  let(:account) { create(:account) }
  let(:native) do
    JSON.generate("claudeAiOauth" => {
      "accessToken" => "old-access", "refreshToken" => "old-refresh",
      "expiresAt" => 1.minute.ago.iso8601, "subscriptionType" => "max", "scopes" => [ "user:inference" ]
    })
  end
  let(:credential) do
    create(:runner_credential, account: account, runner_key: "claude", auth_kind: "oauth_token",
      token: native, expires_at: 1.minute.ago)
  end
  let(:rotated) do
    JSON.generate("claudeAiOauth" => {
      "accessToken" => "new-access", "refreshToken" => "new-refresh", "expiresAt" => 8.hours.from_now.iso8601
    })
  end

  def stub_exchange(&block)
    credential
    transaction_depth = ActiveRecord::Base.connection.open_transactions
    allow(service).to receive(:exchange) do |directory|
      expect(ActiveRecord::Base.connection.open_transactions).to eq(transaction_depth)
      expect(File.stat(directory).mode & 0o777).to eq(0o700)
      expect(File.stat(File.join(directory, ".credentials.json")).mode & 0o777).to eq(0o600)
      expect(File.read(File.join(directory, ".credentials.json"))).to eq(native)
      block&.call(directory)
      File.write(File.join(directory, ".credentials.json"), rotated)
    end
  end

  def stub_child_error(attributes, typed_contract: true)
    exchange = refresh_service::EXCHANGE
    setup = <<~CHILD
      require "agent_harness"
      require "json"
      if #{typed_contract}
        AgentHarness.const_set(:CredentialRefreshError, Class.new(AgentHarness::Error)) unless AgentHarness.const_defined?(:CredentialRefreshError)
      elsif AgentHarness.const_defined?(:CredentialRefreshError)
        AgentHarness.send(:remove_const, :CredentialRefreshError)
      end
      error = AgentHarness::AuthenticationError.new("old-access old-refresh provider-body")
      JSON.parse(#{JSON.generate(attributes).dump}).each do |key, value|
        error.define_singleton_method(key) { value }
      end
      AgentHarness::Authentication.define_singleton_method(:exchange_refresh_token) { |*| raise error }
    CHILD
    stub_const("Runners::RefreshClaudeCredential::EXCHANGE", setup + exchange)
  end

  def stub_paused_spawn(started, release_spawn)
    allow(Process).to receive(:spawn).and_wrap_original do |original, *arguments, **options|
      pid = original.call(*arguments, **options)
      started << pid
      release_spawn.pop
      pid
    end
  end

  def cleanup_exchange_process(worker, pid, release_spawn)
    release_spawn&.push(true)
    worker&.kill
    worker&.join
    if pid
      begin
        unless Process.waitpid(pid, Process::WNOHANG)
          Process.kill("KILL", -pid)
          Process.waitpid(pid)
        end
      rescue Errno::ECHILD, Errno::ESRCH
        nil
      end
    end
  end

  # @spec SUBSCRIPTION-RUNNER-AUTH-017 SUBSCRIPTION-RUNNER-AUTH-019
  it "preserves Runner Login origin when renewal changes the credential source" do
    credential.update!(metadata: { "source" => "browser_completed_login" })
    expect(RunnerCredential.from_runner_login.where(account_id: account.id)).to include(credential)
    stub_exchange

    service.call

    expect(credential.reload.metadata).to include(
      "source" => "server_refresh", "origin" => RunnerCredential::RUNNER_LOGIN_ORIGIN)
    expect(RunnerCredential.from_runner_login.where(account_id: account.id)).to include(credential)
  end

  it "refreshes only the selected record and preserves native account metadata" do
    private_directory = nil
    stub_exchange { |directory| private_directory = directory }
    original_environment = ENV["CLAUDE_CONFIG_DIR"]
    service.call
    parsed = ClaudeCredentials::Secret.parse(credential.reload.token)
    expect(parsed.oauth_token).to eq("new-access")
    expect(parsed.refresh_token).to eq("new-refresh")
    expect(parsed.subscription_type).to eq("max")
    expect(parsed.scopes).to eq([ "user:inference" ])
    expect(credential.expires_at).to be > 7.hours.from_now
    expect(ENV["CLAUDE_CONFIG_DIR"]).to eq(original_environment)
    expect(File).not_to exist(private_directory)
  end

  it "keeps a concurrent reconnect" do
    stub_exchange { credential.update!(token: "new-login") }
    expect { service.call }.to raise_error(refresh_service::Error, /superseded/)
    expect(credential.reload.token).to eq("new-login")
  end

  it "does not recreate a credential deleted during renewal" do
    id = credential.id
    stub_exchange { credential.destroy! }
    expect { service.call }.to raise_error(refresh_service::Error, "superseded")
    expect(RunnerCredential.exists?(id)).to be(false)
  end

  it "never resurrects a revoked credential" do
    stub_exchange { credential.revoke! }
    expect { service.call }.to raise_error(refresh_service::Error, /superseded/)
    expect(credential.reload).to be_revoked
    expect(credential.token).to eq(native)
  end

  it "rejects an unusable result without changing the record" do
    allow(service).to receive(:exchange) do |directory|
      File.write(File.join(directory, ".credentials.json"), '{}')
    end
    expect { service.call }.to raise_error(refresh_service::Error, /invalid_response/)
    expect(credential.reload.token).to eq(native)
  end

  it "rejects malformed nested native data without touching the provider" do
    credential.update!(token: JSON.generate("claudeAiOauth" => [], "accessToken" => "access"))
    expect(service).not_to receive(:exchange)
    expect { service.call }.to raise_error(refresh_service::Error, "missing_refresh_material")
  end

  it "rejects non-string native tokens from a refresh result" do
    allow(service).to receive(:exchange) do |directory|
      payload = JSON.parse(rotated)
      payload.fetch("claudeAiOauth")["accessToken"] = 123
      File.write(File.join(directory, ".credentials.json"), JSON.generate(payload))
    end
    original = credential.token
    expect { service.call }.to raise_error(refresh_service::Error, "invalid_response")
    expect(credential.reload.token).to eq(original)
  end

  it "normalizes legacy native imports before calling the harness" do
    legacy = JSON.generate("accessToken" => "old-access", "refreshToken" => "old-refresh", "expiresAt" => 1.minute.ago.iso8601)
    credential.update!(token: legacy)
    allow(service).to receive(:exchange) do |directory|
      imported = JSON.parse(File.read(File.join(directory, ".credentials.json")))
      expect(imported.fetch("claudeAiOauth").fetch("refreshToken")).to eq("old-refresh")
      File.write(File.join(directory, ".credentials.json"), rotated)
    end
    service.call
    expect(ClaudeCredentials::Secret.parse(credential.reload.token).refresh_token).to eq("new-refresh")
  end

  it "recovers a native commit completed before the exchange deadline was observed", :renewal_boundary_regression do
    expect(service).to receive(:exchange).once do |directory|
      File.write(File.join(directory, ".credentials.json"), rotated)
      raise refresh_service::Error, "deadline_exceeded"
    end

    expect(service.call).to be(true)
    expect(credential.reload.token).to include("new-refresh")
  end

  it "retains a native commit while propagating caller cancellation", :renewal_boundary_regression do
    expect(service).to receive(:exchange).once do |directory|
      File.write(File.join(directory, ".credentials.json"), rotated)
      raise Timeout::Error, "cancelled"
    end

    expect { service.call }.to raise_error(Timeout::Error)
    expect(credential.reload.token).to include("new-refresh")
  end

  context "with production connection locking", :interrupt_refresh_regression do
    # Fixture ThreadMonitor overrides interrupt masks; production uses NullLock.
    self.lock_threads = false

    it "retains a native rotation when the operating drain interrupts the exchange" do
      expect(ActiveRecord::Base.connection.lock).to equal(ActiveSupport::Concurrency::NullLock)
      cancellation = Interrupt.new("operating cancellation")
      expect(service).to receive(:exchange).once do |directory|
        File.write(File.join(directory, ".credentials.json"), rotated)
        Thread.current.raise(cancellation)
      end

      expect { service.call }.to raise_error(Interrupt) do |error|
        expect(error).to equal(cancellation)
      end
      expect(credential.reload.token).to include("new-refresh")
    end

    it "finishes the canonical write before propagating an operating interrupt" do
      expect(ActiveRecord::Base.connection.lock).to equal(ActiveSupport::Concurrency::NullLock)
      cancellation = Interrupt.new("operating cancellation")
      stub_exchange
      expect(service).to receive(:persist).and_wrap_original do |original, *arguments, **options|
        Thread.current.raise(cancellation)
        original.call(*arguments, **options)
      end

      expect { service.call }.to raise_error(Interrupt) do |error|
        expect(error).to equal(cancellation)
      end
      expect(credential.reload.token).to include("new-refresh")
    end
  end

  it "does not mistake unchanged usable material for a completed refresh" do
    payload = JSON.parse(native)
    payload.fetch("claudeAiOauth")["expiresAt"] = 5.minutes.from_now.iso8601
    credential.update!(token: JSON.generate(payload), expires_at: 5.minutes.from_now)
    original = credential.token
    generation = credential.updated_at
    allow(service).to receive(:exchange).and_raise(refresh_service::Error, "deadline_exceeded")

    expect { service.call }.to raise_error(refresh_service::Error, "deadline_exceeded")
    expect(credential.reload.token).to eq(original)
    expect(credential.updated_at).to eq(generation)
  end

  it "retains the canonical grant after a bounded exchange failure" do
    allow(service).to receive(:exchange).and_raise(refresh_service::Error, "exchange_failed")
    original = credential.token
    expect { service.call }.to raise_error(refresh_service::Error, "exchange_failed")
    expect(credential.reload.token).to eq(original)
  end

  it "preserves provider-owned retry metadata across its actual child boundary", :typed_refresh_error_regression do
    stub_child_error({ error_category: "rate_limited", error_code: "throttled", retryable: true, retry_after: 30 })

    expect { service.call }.to raise_error(refresh_service::Error) do |error|
      expect(error).to have_attributes(error_category: "rate_limited", error_code: "throttled",
        retryable: true, retry_after: 30)
      expect(error.full_message).not_to include("old-access", "old-refresh", "provider-body")
    end
    expect(credential.reload.token).to eq(native)
  end

  it "preserves provider-owned invalid-grant metadata without discarding the canonical grant", :typed_refresh_error_regression do
    stub_child_error({ error_category: "authentication", error_code: "invalid_refresh_token", retryable: false })

    expect { service.call }.to raise_error(refresh_service::Error) do |error|
      expect(error).to have_attributes(error_category: "authentication", error_code: "invalid_refresh_token",
        retryable: false, retry_after: nil)
      expect(error.full_message).not_to include("old-access", "old-refresh", "provider-body")
    end
    expect(credential.reload.token).to eq(native)
  end

  describe "permanent failure through the lifecycle" do
    let(:lifecycle) { Runners::ManagedCredentialLifecycle }

    %w[invalid_refresh_token refresh_token_reused refresh_token_revoked refresh_token_expired].each do |code|
      # @spec SUBSCRIPTION-RUNNER-AUTH-019
      it "requires reconnection and skips another exchange after #{code}" do
        stub_child_error({ error_category: "authentication", error_code: code, retryable: false })
        expect(lifecycle.refresh_if_near_expiry!(credential, runner_key: "claude", lease_held: true)).to eq(:requires_reconnect)
        expect(lifecycle.readiness(credential.reload, runner_key: "claude")).to eq(:requires_reconnect)
        expect(credential).to have_attributes(token: native, revoked_at: nil)
        expect(Process).not_to receive(:spawn)
        expect(lifecycle.refresh_if_near_expiry!(credential, runner_key: "claude", lease_held: true)).to eq(:requires_reconnect)
      end
    end

    [ [ "transport", "transport_failure", false ], [ "authentication", "invalid_refresh_token", true ] ].each do |category, code, retryable|
      # @spec SUBSCRIPTION-RUNNER-AUTH-019
      it "leaves #{category}/#{code}/#{retryable} recoverable" do
        stub_child_error({ error_category: category, error_code: code, retryable: retryable })
        expect(lifecycle.refresh_if_near_expiry!(credential, runner_key: "claude", lease_held: true)).to eq(:refresh_failed)
        expect(lifecycle.readiness(credential.reload, runner_key: "claude")).to eq(:refreshable)
      end
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-019
    it "does not carry the rejected generation into a replacement canonical write" do
      stub_child_error({ error_category: "authentication", error_code: "refresh_token_revoked", retryable: false })
      lifecycle.refresh_if_near_expiry!(credential, runner_key: "claude", lease_held: true)
      travel 1.second do
        credential.update!(token: rotated, expires_at: 8.hours.from_now)
      end
      expect(lifecycle.readiness(credential.reload, runner_key: "claude")).to eq(:fresh)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-019
    it "does not reject a newer credential when an older exchange fails" do
      stub_child_error({ error_category: "authentication", error_code: "invalid_refresh_token", retryable: false })
      allow(Process).to receive(:spawn).and_wrap_original do |original, *arguments, **options|
        pid = original.call(*arguments, **options)
        credential.update!(token: rotated, expires_at: 8.hours.from_now)
        pid
      end
      lifecycle.refresh_if_near_expiry!(credential, runner_key: "claude", lease_held: true)
      expect(lifecycle.readiness(credential.reload, runner_key: "claude")).to eq(:fresh)
      expect(credential.token).to eq(rotated)
    end
  end

  it "does not classify legacy untyped failures as invalid grants", :typed_refresh_error_regression do
    stub_child_error({ error_category: "authentication", error_code: "invalid_credential", retryable: false }, typed_contract: false)

    expect { service.call }.to raise_error(refresh_service::Error, "exchange_failed") do |error|
      expect(error).to have_attributes(error_category: nil, error_code: "exchange_failed", retryable: false)
    end
    expect(credential.reload.token).to eq(native)
  end

  it "rejects unsafe structured error fields without exposing credential material", :typed_refresh_error_regression do
    stub_child_error({ error_category: "authentication", error_code: "old-refresh", retryable: false })

    expect { service.call }.to raise_error(refresh_service::Error, "exchange_failed") do |error|
      expect(error).to have_attributes(error_category: nil, error_code: "exchange_failed", retryable: false)
      expect(error.full_message).not_to include("old-access", "old-refresh", "provider-body")
    end
    expect(credential.reload.token).to eq(native)
  end

  it "leaves opaque long-lived credentials untouched" do
    credential.update!(token: "long-lived-token", long_lived: true, expires_at: nil)
    expect(service).not_to receive(:exchange)
    expect { service.call }.to raise_error(refresh_service::Error, "unavailable")
    expect(credential.reload.token).to eq("long-lived-token")
  end

  it "rejects oversized native results before canonical persistence" do
    allow(service).to receive(:exchange) do |directory|
      File.write(File.join(directory, ".credentials.json"), "x" * (refresh_service::MAX_NATIVE_BYTES + 1))
    end
    original = credential.token
    expect { service.call }.to raise_error(refresh_service::Error, "invalid_response")
    expect(credential.reload.token).to eq(original)
  end

  it "round-trips the real public harness API in a child with mocked HTTP" do
    stub_const("Runners::RefreshClaudeCredential::EXCHANGE", <<~'CHILD')
      require "json"
      require "webmock"
      include WebMock::API
      WebMock.enable!
      WebMock.disable_net_connect!
      stub_request(:post, /.*/).to_return(status: 200,
        body: JSON.generate(access_token: "child-access", refresh_token: "child-refresh", expires_in: 3600),
        headers: { "Content-Type" => "application/json" })
      require "agent_harness"
      AgentHarness::Authentication.exchange_refresh_token(:claude)
    CHILD
    original_environment = ENV["CLAUDE_CONFIG_DIR"]

    service.call

    parsed = ClaudeCredentials::Secret.parse(credential.reload.token)
    expect(parsed.oauth_token).to eq("child-access")
    expect(parsed.refresh_token).to eq("child-refresh")
    expect(ENV["CLAUDE_CONFIG_DIR"]).to eq(original_environment)
  end

  it "does not begin renewal when the caller's budget is exhausted", :renewal_boundary_regression do
    selected_service = refresh_service.new(credential, timeout: 0)
    expect(selected_service).not_to receive(:exchange)
    expect { selected_service.call }
      .to raise_error(refresh_service::Error, "deadline_exceeded")
  end

  it "bounds an actual exchange child by the caller's shorter deadline", :renewal_boundary_regression do
    stub_const("Runners::RefreshClaudeCredential::EXCHANGE", "sleep 30")
    selected = credential
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    expect { refresh_service.call(credential: selected, timeout: 0.05) }
      .to raise_error(refresh_service::Error, "deadline_exceeded")
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).to be < 3
    expect(selected.reload.token).to eq(native)
  end

  it "runs the public harness API with a private child environment" do
    service = refresh_service.new(credential)
    status = instance_double(Process::Status, success?: true)
    allow(Process).to receive(:spawn).and_return(123)
    allow(Process).to receive(:waitpid2).with(123, Process::WNOHANG).and_return([ 123, status ])
    expect(Process).not_to receive(:kill)
    original_environment = ENV["CLAUDE_CONFIG_DIR"]

    service.send(:exchange, "/private/selected-credential")

    expect(Process).to have_received(:spawn).with(
      { "CLAUDE_CONFIG_DIR" => "/private/selected-credential" }, RbConfig.ruby,
      "-rbundler/setup", "-e", refresh_service::EXCHANGE,
      pgroup: true, in: File::NULL, out: File::NULL, err: File::NULL
    )
    expect(ENV["CLAUDE_CONFIG_DIR"]).to eq(original_environment)
  end

  it "reaps its actual child when cancellation races with process creation" do
    stub_const("Runners::RefreshClaudeCredential::EXCHANGE", "sleep 30")
    service = refresh_service.new(credential)
    started = Queue.new
    release_spawn = Queue.new
    stub_paused_spawn(started, release_spawn)
    worker = Thread.new do
      service.send(:exchange, "/private/unused")
    rescue Timeout::Error
      :cancelled
    end
    pid = Timeout.timeout(5) { started.pop }
    worker.raise(Timeout::Error)
    release_spawn << true

    expect(worker.value).to eq(:cancelled)
    expect { Process.waitpid(pid, Process::WNOHANG) }.to raise_error(Errno::ECHILD)
  ensure
    cleanup_exchange_process(worker, pid, release_spawn)
  end

  it "kills and reaps only its own exchange process group on deadline" do
    service = refresh_service.new(credential, timeout: 1)
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(now, now + 2)
    allow(Process).to receive(:spawn).and_return(123)
    allow(Process).to receive(:waitpid2).with(123, Process::WNOHANG).and_return(nil)
    expect(Process).to receive(:kill).with("KILL", -123).ordered
    expect(Process).to receive(:waitpid).with(123).ordered

    expect { service.send(:exchange, "/private/store") }
      .to raise_error(refresh_service::Error, "deadline_exceeded")
  end
end
