# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClaudeLoginSessions::InteractiveLogin do
  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, account: account) }
  let(:session_record) { create(:claude_login_session, account: account, created_by: user) }
  let(:backend) { instance_double(Containers::Backends::LocalDocker) }
  let(:coordination) { instance_double(ClaudeLoginSessions::Coordination, clear!: true) }

  before do
    allow(ClaudeLoginSessions::Coordination).to receive(:new).with(session: session_record).and_return(coordination)
  end

  # @spec CONTAINER-RUNTIME-001
  it "places login-container security options in Docker HostConfig" do
    container = instance_double(Docker::Container, id: "synthetic-login")
    allow(backend).to receive_messages(create_container: container, start_container: nil,
      exec_in_container: [ [], [], 0 ])

    described_class.new(session: session_record, backend: backend).send(:create_container!)

    expect(backend).to have_received(:create_container).with(hash_including(
      "HostConfig" => hash_including("ReadonlyRootfs" => true, "CapDrop" => [ "ALL" ],
        "CapAdd" => [ "CHOWN" ], "SecurityOpt" => [ "no-new-privileges:true" ])
    ))
  end

  describe "#consume_output" do
    # @spec SUBSCRIPTION-RUNNER-AUTH-012
    it "captures a complete URL terminated by terminal controls without a newline" do
      service = described_class.new(session: session_record, backend: backend)
      service.send(:consume_output, "https://claude.com/cai/oauth/authorize?state=complete\e[?25h")
      expect(session_record.reload.oauth_url).to eq("https://claude.com/cai/oauth/authorize?state=complete")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-012
    it "waits for the complete OAuth state across output chunks" do
      service = described_class.new(session: session_record, backend: backend)
      service.send(:consume_output, "https://claude.com/cai/oauth/authorize?state=first")
      expect(session_record.reload.oauth_url).to be_nil

      service.send(:consume_output, "-second&code_challenge=challenge\r\n")
      expect(session_record.reload.oauth_url).to eq("https://claude.com/cai/oauth/authorize?state=first-second&code_challenge=challenge")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-012
    it "excludes terminal formatting split across output chunks from the OAuth state" do
      service = described_class.new(session: session_record, backend: backend)
      service.send(:consume_output, "\e[32mhttps://claude.com/cai/oauth/authorize?state=complete\e[?")
      service.send(:consume_output, "25h\e[0m\r\n")

      expect(session_record.reload.oauth_url).to eq("https://claude.com/cai/oauth/authorize?state=complete")
    end

    it "detects an OAuth URL split across PTY chunks" do
      service = described_class.new(session: session_record, backend: backend)

      service.send(:consume_output, "Open this URL: https://claude.")
      service.send(:consume_output, "com/cai/oauth/authorize?code=true\r\n")

      expect(session_record.reload.oauth_url).to eq("https://claude.com/cai/oauth/authorize?code=true")
      expect(session_record.status).to eq("awaiting_code")
    end
  end

  describe "#cleanup" do
    # @spec SUBSCRIPTION-RUNNER-AUTH-013
    it "removes the container even when coordination cleanup fails" do
      service = described_class.new(session: session_record, backend: backend)
      container = instance_double(Docker::Container)
      service.instance_variable_set(:@container, container)
      allow(backend).to receive(:stop_container)
      allow(backend).to receive(:delete_container)
      allow(coordination).to receive(:clear!).and_raise(IOError, "Redis unavailable")

      expect { service.cleanup }.to raise_error(IOError, "Redis unavailable")
      expect(backend).to have_received(:delete_container).with(container, force: true)
    end

    it "closes any open login IO handles" do
      service = described_class.new(session: session_record, backend: backend)
      input_reader, input_writer = IO.pipe

      service.instance_variable_set(:@reader, input_reader)
      service.instance_variable_set(:@writer, input_writer)

      service.cleanup

      expect(input_reader).to be_closed
      expect(input_writer).to be_closed
    end
  end

  describe "#run_login_exec!" do
    it "streams the login through the backend instead of shelling out to docker" do
      context = build_login_exec_context(session_record: session_record, backend: backend)

      expect(context[:service].send(:run_login_exec!)).to eq(0)
      expect(context[:observed][:container]).to eq(context[:container])
      expect(context[:observed][:command]).to eq([ "sh", "-lc", "mkdir -p /home/agent/.claude-session && claude auth login" ])
      expect(context[:observed][:options]).to include(
        "User" => "agent",
        tty: true,
        wait: a_value > 0,
        deadline: a_value > 0,
        stdin: context[:input_reader],
        "Env" => [ "HOME=/home/agent", "CLAUDE_CONFIG_DIR=/home/agent/.claude-session" ]
      )
    ensure
      close_pipe_context(context)
    end

    it "relays streamed oauth output back into the session state" do
      context = build_login_exec_context(session_record: session_record, backend: backend)

      context[:service].send(:run_login_exec!)

      expect(session_record.reload.oauth_url).to eq("https://claude.ai/device")
    ensure
      close_pipe_context(context)
    end
  end

  describe "#finalize_process!" do
    let(:service) { described_class.new(session: session_record, backend: backend) }
    let(:container) { instance_double(Docker::Container) }
    let(:native_auth) { { claudeAiOauth: { accessToken: "synthetic", expiresAt: 1.hour.from_now.to_i * 1000 } }.to_json }

    before do
      service.instance_variable_set(:@container, container)
      allow(backend).to receive(:exec_in_container).and_return([ [ native_auth ], [], 0 ])
      allow(backend).to receive(:stop_container)
      allow(backend).to receive(:delete_container)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-013
    it "fails visibly when credential validation raises after finalization cleanup" do
      allow(backend).to receive(:exec_in_container).and_return([ [ { claudeAiOauth: {} }.to_json ], [], 0 ])
      service.instance_variable_set(:@running, true)

      thread = service.send(:spawn_worker_thread) { service.send(:finalize_process!, 0) }

      expect(thread.join(3)).to eq(thread)
      expect(session_record.reload).to be_failed
      expect(session_record.error_message).to include("ArgumentError")
      expect(account.runner_credentials).to be_empty
      expect(account.account_activity_events.where(action: "runner.claude_login_failed").count).to eq(1)
      expect(backend).to have_received(:delete_container).with(container, force: true).at_least(:once)
      expect(service.send(:running?)).to be(false)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-013
    it "preserves a terminal failure when a stopped worker later raises" do
      session_record.fail!("Login cancelled")

      thread = service.send(:spawn_worker_thread) { raise IOError, "closed login pipe" }

      expect(thread.join(3)).to eq(thread)
      expect(session_record.reload.error_message).to eq("Login cancelled")
      expect(account.account_activity_events.where(action: "runner.claude_login_failed")).to be_empty
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-013
    it "does not capture credentials after the session has failed" do
      session_record.fail!("Session cancelled")
      expect { service.send(:finalize_process!, 0) }.not_to change(RunnerCredential, :count)
      expect(session_record.reload).to be_failed
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-015
    it "does not capture credentials after the session deadline" do
      session_record.update!(expires_at: 1.second.ago, status: "authorizing")
      expect { service.send(:finalize_process!, 0) }.not_to change(RunnerCredential, :count)
      expect(session_record.reload).to be_failed
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-011
    it "requires an observed successful exit status before capturing credentials" do
      expect { service.send(:finalize_process!, nil) }.not_to change(RunnerCredential, :count)
      expect(session_record.reload).to be_failed
    end
  end

  describe "#persist_captured_credentials!" do
    let(:service) { described_class.new(session: session_record, backend: backend) }
    let(:credentials_json) do
      {
        "claudeAiOauth" => {
          "accessToken" => "access-token",
          "refreshToken" => "refresh-token",
          "expiresAt" => 30.days.from_now.iso8601,
          "scopes" => [ "user:inference" ],
          "subscriptionType" => "max"
        }
      }.to_json
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-015
    [ nil, { "unexpected" => "object" } ].each do |invalid_token|
      it "rejects a #{invalid_token.class} access token without changing the credential" do
        existing = create(:runner_credential, account: account, created_by: user,
          runner_key: "claude", name: session_record.credential_name, token: "original")
        payload = JSON.parse(credentials_json)
        payload["claudeAiOauth"]["accessToken"] = invalid_token

        expect { service.send(:persist_captured_credentials!, JSON.generate(payload)) }.to raise_error(ArgumentError)
        expect(existing.reload.token).to eq("original")
      end
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-015
    [ nil, "invalid-date", "2000-01-01T00:00:00Z" ].each do |invalid_expiry|
      it "rejects unusable expiry #{invalid_expiry.inspect}" do
        payload = JSON.parse(credentials_json)
        payload["claudeAiOauth"]["expiresAt"] = invalid_expiry

        expect { service.send(:persist_captured_credentials!, JSON.generate(payload)) }.to raise_error(ArgumentError)
        expect(account.runner_credentials).to be_empty
      end
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-015
    it "rolls back a credential replacement when session persistence fails" do
      existing = create(:runner_credential, account: account, created_by: user,
        runner_key: "claude", name: session_record.credential_name, token: "original")
      allow(session_record).to receive(:update!).and_raise(ActiveRecord::StatementInvalid, "session write failed")

      expect { service.send(:persist_captured_credentials!, credentials_json) }.to raise_error(ActiveRecord::StatementInvalid)
      expect(existing.reload.token).to eq("original")
    end

    it "reactivates a revoked credential with the same name" do
      revoked_credential = create(
        :runner_credential,
        account: account,
        created_by: user,
        runner_key: "claude",
        name: session_record.credential_name,
        revoked_at: 1.day.ago
      )

      service.send(:persist_captured_credentials!, credentials_json)

      expect(revoked_credential.reload.revoked_at).to be_nil
      expect(RunnerCredential.active).to include(revoked_credential)
      expect(revoked_credential.token).to eq(credentials_json)
      expect(revoked_credential.expires_at).to be_present
      expect(revoked_credential.metadata["access_token_expires_at"]).to be_present
      expect(session_record.reload.runner_credential).to eq(revoked_credential)
      expect(session_record.status).to eq("completed")
    end

    it "reuses an existing Claude OAuth credential with the requested name" do
      existing_credential = create(
        :runner_credential,
        account: account,
        created_by: user,
        runner_key: "claude",
        name: session_record.credential_name
      )

      service.send(:persist_captured_credentials!, credentials_json)

      expect(RunnerCredential.where(account: account, runner_key: "claude", auth_kind: "oauth_token").count).to eq(1)
      expect(existing_credential.reload.token).to eq(credentials_json)
      expect(existing_credential.expires_at).to be_present
      expect(existing_credential.metadata["access_token_expires_at"]).to be_present
      expect(session_record.reload.runner_credential).to eq(existing_credential)
      expect(session_record.status).to eq("completed")
    end

    it "creates a new Claude OAuth credential instead of renaming a different one" do
      existing_credential = create(
        :runner_credential,
        account: account,
        created_by: user,
        runner_key: "claude",
        name: "Previously Saved Claude Login"
      )

      service.send(:persist_captured_credentials!, credentials_json)

      expect(existing_credential.reload.name).to eq("Previously Saved Claude Login")
      created_credential = session_record.reload.runner_credential
      expect(created_credential).to be_present
      expect(created_credential).not_to eq(existing_credential)
      expect(created_credential.name).to eq(session_record.credential_name)
      expect(created_credential.token).to eq(credentials_json)
      expect(RunnerCredential.where(account: account, runner_key: "claude", auth_kind: "oauth_token").count).to eq(2)
    end

    it "marks the captured runner credential as short-lived using the parsed expiry" do
      freeze_time do
        service.send(:persist_captured_credentials!, credentials_json)

        credential = session_record.reload.runner_credential

        expect(credential.long_lived).to be(false)
        expect(credential.expires_at).to be_within(1.second).of(30.days.from_now)
      end
    end

    it "stores the captured credential under the requested target runner key" do
      session_record.update!(metadata: { "target_runner_key" => "omp" })

      service.send(:persist_captured_credentials!, credentials_json)

      expect(session_record.reload.runner_credential.runner_key).to eq("omp")
    end
  end

  describe "#enforce_deadline!" do
    it "fails and cleans up the worker once the session expires" do
      service = described_class.new(session: session_record, backend: backend)
      session_record.update!(expires_at: 1.second.ago)
      allow(service).to receive(:cleanup)

      service.send(:enforce_deadline!)

      expect(session_record.reload).to be_failed
      expect(session_record.error_message).to eq("This Claude login session expired before the browser login completed.")
      expect(service).to have_received(:cleanup)
    end
  end

  describe "thread worker context" do
    # @spec SUBSCRIPTION-RUNNER-AUTH-013
    it "fails the session and removes its container when a worker raises" do
      service = described_class.new(session: session_record, backend: backend)
      container = instance_double(Docker::Container)
      service.instance_variable_set(:@container, container)
      service.instance_variable_set(:@running, true)
      allow(backend).to receive(:stop_container)
      allow(backend).to receive(:delete_container)

      thread = service.send(:spawn_worker_thread) { raise IOError, "private native output" }
      expect(thread.join(3)).to eq(thread)
      expect(session_record.reload).to be_failed
      expect(session_record.error_message).to include("IOError")
      expect(session_record.error_message).not_to include("private native output")
      expect(backend).to have_received(:delete_container).with(container, force: true)
      expect(coordination).to have_received(:clear!)
      expect(service.send(:running?)).to be(false)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-013
    it "allows a reload while a login worker is waiting for input" do
      service = described_class.new(session: session_record, backend: backend)
      interlock = ActiveSupport::Dependencies::Interlock.new
      executor = Class.new(ActiveSupport::Executor)
      hook = Object.new
      hook.define_singleton_method(:run) { interlock.start_running }
      hook.define_singleton_method(:complete) { |_| interlock.done_running }
      executor.register_hook(hook)
      allow(Rails.application).to receive(:executor).and_return(executor)
      entered, release, reloaded = Queue.new, Queue.new, Queue.new
      worker = service.send(:spawn_worker_thread) { entered << true; release.pop }
      entered.pop
      reloader = Thread.new { interlock.unloading { reloaded << true } }

      expect(reloaded.pop(timeout: 1)).to be(true)
    ensure
      release << true if release
      worker&.join(2)
      reloader&.join(2)
    end

    it "wraps worker blocks with the Rails executor, an AR connection, and tenant context" do
      service = described_class.new(session: session_record, backend: backend)
      executor = object_double(Rails.application.executor)
      connection_pool = ActiveRecord::Base.connection_pool
      wrapped_with_connection = false

      allow(Rails.application).to receive(:executor).and_return(executor)
      allow(connection_pool).to receive(:with_connection).and_wrap_original do |original, *args, &block|
        wrapped_with_connection = true
        original.call(&block)
      end
      allow(TenantContext).to receive(:with_system_access).and_call_original
      allow(TenantContext).to receive(:with).and_call_original

      expect(executor).to receive(:wrap).and_yield

      executed = Queue.new
      thread = service.send(:spawn_worker_thread) { service.send(:run_in_thread_context) { executed << :ran } }
      thread.join

      expect(executed.pop).to eq(:ran)
      expect(wrapped_with_connection).to be(true)
      expect(TenantContext).to have_received(:with_system_access)
      expect(TenantContext).to have_received(:with).with(have_attributes(id: session_record.account_id))
    end
  end

  def build_login_exec_context(session_record:, backend:)
    input_reader, input_writer = IO.pipe
    service = described_class.new(session: session_record, backend: backend)
    container = instance_double(Docker::Container)
    observed = {}

    service.instance_variable_set(:@container, container)
    service.instance_variable_set(:@reader, input_reader)
    service.instance_variable_set(:@writer, input_writer)

    allow(backend).to receive(:exec_in_container_with_stdin) do |passed_container, command, **options, &block|
      observed[:container] = passed_container
      observed[:command] = command
      observed[:options] = options
      block.call("Visit https://claude.ai/device\r\n")
      [ [], [], 0 ]
    end

    {
      service: service,
      container: container,
      observed: observed,
      input_reader: input_reader,
      input_writer: input_writer
    }
  end

  def close_pipe_context(context)
    return unless context

    context[:input_reader].close unless context[:input_reader].closed?
    context[:input_writer].close unless context[:input_writer].closed?
  end
end
