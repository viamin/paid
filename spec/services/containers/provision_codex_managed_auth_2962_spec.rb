# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

RSpec.describe Containers::Provision do # @spec SUBSCRIPTION-RUNNER-AUTH-002
  # Codex managed subscription auth (RDR-041 / #2962).
  let(:local_backend) do
    instance_double(
      Containers::Backends::Base,
      identifier: "local",
      remote?: false,
      supports_host_paths?: true
    )
  end

  let(:remote_backend) do
    instance_double(
      Containers::Backends::RemoteDocker,
      identifier: "elguapo",
      remote?: true,
      supports_host_paths?: false
    )
  end

  let(:account) { create(:account) }
  let(:project) do
    create(:project, account: account, created_by: create(:user, account: account))
  end
  let(:agent_run) { create(:agent_run, project: project) }
  let(:container) { instance_double(Docker::Container, id: "codex-provenance-container") }

  let(:valid_codex_auth) { file_fixture("codex_auth_valid.json").read }

  def create_codex_credential(token:, expires_at: nil)
    create(
      :runner_credential,
      account: project.account,
      created_by: project.created_by,
      runner_key: "codex",
      auth_kind: "oauth_token",
      token: token,
      expires_at: expires_at
    )
  end

  def build_service(backend: local_backend, credential: nil, container: self.container, agent_run: self.agent_run)
    svc = described_class.new(agent_run: agent_run, project: project, backend: backend)
    allow(svc).to receive_messages(
      container: container,
      codex_local_config_path: nil,
      codex_subscription_auth_host_mount_path: nil,
      codex_subscription_auth_mount: nil,
      log_system: nil
    )
    allow(svc).to receive(:codex_managed_runner_credential).and_return(credential) if credential
    svc
  end

  def authorize_harvest(credential, container_id: container.id)
    RunnerAuthMaterialization.create!(
      account: account,
      project: project,
      agent_run: agent_run,
      runner_credential: credential,
      runner_key: "codex",
      auth_source: "managed",
      container_id: container_id,
      credential_updated_at: credential.updated_at,
      materialized_at: Time.current
    )
  end

  describe "managed materialization without a host bind mount (AC1)" do
    # @spec SUBSCRIPTION-RUNNER-AUTH-006
    it "selects an expired unrevoked Codex credential for the existing refresh lifecycle" do
      credential = create_codex_credential(token: valid_codex_auth, expires_at: 1.minute.ago)
      allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:codex).and_return(true)
      svc = build_service

      expect(svc.send(:codex_managed_runner_credential)).to eq(credential)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-006
    it "uses an older fresh credential for eligibility when a newer expiry cannot refresh" do
      fresh = create_codex_credential(token: valid_codex_auth)
      create_codex_credential(token: valid_codex_auth, expires_at: 1.minute.ago)
      allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:codex).and_return(false)
      svc = build_service(backend: remote_backend)

      expect(svc.send(:managed_subscription_credential_for, "codex", require_active: false)).to eq(fresh)
    end

    it "writes auth.json into the container from the managed RunnerCredential" do
      credential = create_codex_credential(token: valid_codex_auth)
      svc = build_service(credential: credential)

      written = {}
      allow(svc).to receive(:write_container_file) { |path, content| written[path] = content }
      allow(svc).to receive(:refresh_codex_managed_credential!).and_return(nil)
      allow(svc).to receive(:seed_codex_managed_config!)
      allow(svc).to receive(:seed_codex_notify_hook!)

      svc.send(:seed_codex_credentials!)

      expect(JSON.parse(written.fetch("/home/agent/.codex/auth.json")).dig("tokens", "refresh_token"))
        .to eq("v1.managed-codex-refresh-token")

      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "materialization").last
      expect(attempt).to have_attributes(
        auth_source: "managed", materialization_mode: "native_file",
        runner_credential: credential, result: "materialized"
      )
      expect(attempt.metadata).not_to include("managed-codex-refresh-token")
      expect(RunnerAuthMaterialization.last).to have_attributes(
        runner_credential: credential, runner_key: "codex", auth_source: "managed",
        container_id: container.id, credential_updated_at: credential.updated_at
      )
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-001 SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects a canonical credential without the selected subscription account before remote materialization" do
      identity_less = JSON.parse(valid_codex_auth)
      identity_less.fetch("tokens").delete("account_id")
      credential = create_codex_credential(token: JSON.generate(identity_less))
      agent_run.update!(runner: create(:runner, user: project.created_by, runner_key: "codex", auth_type: "subscription"))
      svc = build_service(backend: remote_backend, credential: credential)

      expect(svc).not_to receive(:write_container_file)

      expect { svc.send(:seed_codex_credentials!) }
        .to raise_error(Containers::Provision::ManagedCredentialRefreshFailedError)

      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "materialization").last
      expect(attempt).to have_attributes(result: "refresh_failed", failure_reason: "managed_credential_identity_missing")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-001 SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects API-key billing in a canonical credential before remote materialization" do
      api_key_billed = JSON.parse(valid_codex_auth)
      api_key_billed["OPENAI_API_KEY"] = "synthetic-api-key-billing"
      credential = create_codex_credential(token: JSON.generate(api_key_billed))
      agent_run.update!(runner: create(:runner, user: project.created_by, runner_key: "codex", auth_type: "subscription"))
      svc = build_service(backend: remote_backend, credential: credential)

      expect(svc).not_to receive(:write_container_file)

      expect { svc.send(:seed_codex_credentials!) }
        .to raise_error(Containers::Provision::ManagedCredentialRefreshFailedError)

      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "materialization").last
      expect(attempt).to have_attributes(result: "refresh_failed", failure_reason: "managed_credential_billing_mismatch")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-001 SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects auth_mode API-key billing before remote materialization" do
      api_key_billed = JSON.parse(valid_codex_auth)
      api_key_billed["auth_mode"] = "api_key"
      credential = create_codex_credential(token: JSON.generate(api_key_billed))
      agent_run.update!(runner: create(:runner, user: project.created_by, runner_key: "codex", auth_type: "subscription"))
      svc = build_service(backend: remote_backend, credential: credential)

      expect(svc).not_to receive(:write_container_file)

      expect { svc.send(:seed_codex_credentials!) }
        .to raise_error(Containers::Provision::ManagedCredentialRefreshFailedError)

      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "materialization").last
      expect(attempt).to have_attributes(result: "refresh_failed", failure_reason: "managed_credential_billing_mismatch")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009
    it "binds provenance to the generation that supplied the written bytes" do
      credential = create_codex_credential(token: valid_codex_auth)
      materialized_generation = credential.updated_at
      replacement = JSON.parse(valid_codex_auth)
      replacement["tokens"]["refresh_token"] = "v1.concurrent-refresh-token"
      svc = build_service(credential: credential)

      allow(svc).to receive(:write_container_file) do
        credential.update!(token: JSON.generate(replacement))
      end
      allow(svc).to receive(:refresh_codex_managed_credential!).and_return(nil)
      allow(svc).to receive(:seed_codex_managed_config!)
      allow(svc).to receive(:seed_codex_notify_hook!)

      svc.send(:seed_codex_credentials!)

      expect(RunnerAuthMaterialization.last.credential_updated_at).to eq(materialized_generation)
      expect(RunnerAuthMaterialization.last.credential_updated_at).not_to eq(credential.reload.updated_at)
    end

    it "marks the credential last_used_at when materialized" do
      credential = create_codex_credential(token: valid_codex_auth, expires_at: nil)
      svc = build_service(credential: credential)

      allow(svc).to receive(:write_container_file)
      allow(svc).to receive(:refresh_codex_managed_credential!).and_return(nil)
      allow(svc).to receive(:seed_codex_managed_config!)
      allow(svc).to receive(:seed_codex_notify_hook!)

      expect { svc.send(:seed_codex_credentials!) }.to change { credential.reload.last_used_at }.from(nil)
    end

    it "falls back to the host-mount path when no managed credential exists" do
      svc = build_service
      allow(svc).to receive_messages(
        materialize_managed_codex_credentials!: false,
        codex_subscription_auth?: true,
        codex_subscription_auth_mount: nil,
        record_auth_attempt!: nil,
        seed_codex_config!: nil,
        seed_codex_notify_hook!: nil
      )

      svc.send(:seed_codex_credentials!)

      expect(svc).to have_received(:seed_codex_config!)
    end
  end

  describe "harvesting a rotated auth.json back into the credential (AC2)" do
    let(:credential) { create_codex_credential(token: valid_codex_auth) }

    def rotated_codex_auth
      payload = JSON.parse(valid_codex_auth)
      payload["tokens"]["access_token"] = "eyJrotated-access-token"
      payload["tokens"]["refresh_token"] = "v1.rotated-refresh-token"
      JSON.generate(payload)
    end

    it "updates the canonical RunnerCredential with rotated state" do
      svc = build_service(credential: credential)
      authorize_harvest(credential)
      encoded = Base64.strict_encode64(rotated_codex_auth)
      allow(local_backend).to receive(:exec_in_container).and_return([ [ encoded ], [], 0 ])

      svc.send(:harvest_codex_managed_credential!)

      credential.reload
      parsed = JSON.parse(credential.token)
      expect(parsed["tokens"]["access_token"]).to eq("eyJrotated-access-token")
      expect(parsed["tokens"]["refresh_token"]).to eq("v1.rotated-refresh-token")

      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "harvest").last
      expect(attempt).not_to be_nil
      expect(attempt.auth_source).to eq("managed")
      expect(attempt.result).to eq("harvested")
      expect(attempt.metadata).not_to include("rotated-refresh-token")
    end

    it "records a skipped harvest when no rotated credential is returned" do
      svc = build_service(credential: credential)
      authorize_harvest(credential)
      allow(local_backend).to receive(:exec_in_container).and_return([ [], [], 0 ])

      result = svc.send(:harvest_codex_managed_credential!)

      expect(result.performed?).to be(false)
      expect(result.reason).to eq("no_rotated_credential")
      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "harvest").last
      expect(attempt.result).to eq("skipped")
    end

    it "records a harvest failure when the container exec fails" do
      svc = build_service(credential: credential)
      authorize_harvest(credential)
      allow(local_backend).to receive(:exec_in_container).and_return([ [], [ "boom" ], 1 ])

      result = svc.send(:harvest_codex_managed_credential!)

      expect(result.performed?).to be(false)
      expect(result.reason).to eq("harvest_failed")
      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "harvest").last
      expect(attempt.result).to eq("harvest_failed")
    end

    it "does not corrupt the credential when the rotated payload is malformed" do
      original_token = credential.token
      svc = build_service(credential: credential)
      authorize_harvest(credential)
      encoded = Base64.strict_encode64('{"tokens":{}}')
      allow(local_backend).to receive(:exec_in_container).and_return([ [ encoded ], [], 0 ])

      svc.send(:harvest_codex_managed_credential!)

      expect(credential.reload.token).to eq(original_token)
      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "harvest").last
      expect(attempt.result).to eq("harvest_failed")
      expect(attempt.failure_reason).to eq("malformed_rotated_credential")
    end

    it "records a harvest failure when the rotated payload has no access token" do
      original_token = credential.token
      svc = build_service(credential: credential)
      authorize_harvest(credential)
      refresh_only = JSON.parse(valid_codex_auth)
      refresh_only["tokens"].delete("access_token")
      encoded = Base64.strict_encode64(JSON.generate(refresh_only))
      allow(local_backend).to receive(:exec_in_container).and_return([ [ encoded ], [], 0 ])

      result = svc.send(:harvest_codex_managed_credential!)

      expect(result.performed?).to be(false)
      expect(result.reason).to eq("rotated_credential_missing_access_token")
      expect(credential.reload.token).to eq(original_token)
      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "harvest").last
      expect(attempt.result).to eq("harvest_failed")
      expect(attempt.failure_reason).to eq("rotated_credential_missing_access_token")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009
    it "refuses a harvest with no materialization provenance" do
      svc = build_service(credential: credential)

      expect(local_backend).not_to receive(:exec_in_container)
      result = svc.send(:harvest_codex_managed_credential!)

      expect(result.performed?).to be(false)
      expect(RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "harvest").last).to have_attributes(
        auth_source: "none", result: "skipped", failure_reason: "materialization_unconfirmed"
      )
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009
    it "executes unknown container auth without a current-selection lease or writeback" do
      svc = build_service(credential: credential)
      allow(svc).to receive(:with_codex_managed_auth_lock)
      allow(svc).to receive(:with_codex_host_auth_lock)
      allow(svc).to receive(:sync_codex_auth_file_to_source!)
      allow(local_backend).to receive(:exec_in_container).and_return([ [], [], 0 ])
      allow(container).to receive(:info).and_return({ "State" => { "Running" => true, "ExitCode" => 0 } })

      svc.execute([ "codex", "exec", "prompt" ])

      expect(svc).not_to have_received(:with_codex_managed_auth_lock)
      expect(svc).not_to have_received(:with_codex_host_auth_lock)
      expect(svc).not_to have_received(:sync_codex_auth_file_to_source!)
      expect(RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "lease")).to be_empty
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009
    it "writes an old container harvest only to its materialized credential after selection changes" do
      authorize_harvest(credential)
      newer = create_codex_credential(token: valid_codex_auth)
      svc = build_service(credential: newer)
      encoded = Base64.strict_encode64(rotated_codex_auth)
      allow(local_backend).to receive(:exec_in_container).and_return([ [ encoded ], [], 0 ])

      svc.send(:harvest_codex_managed_credential!)

      expect(JSON.parse(credential.reload.token).dig("tokens", "refresh_token")).to eq("v1.rotated-refresh-token")
      expect(newer.reload.token).to eq(valid_codex_auth)
      expect(RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "harvest").last.runner_credential).to eq(credential)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "releases the shared Codex credential lease before command execution" do
      authorize_harvest(credential)
      svc = build_service(credential: credential)
      lockfile = svc.send(:codex_managed_auth_lockfile_path)
      allow(container).to receive(:info).and_return({ "State" => { "Running" => true, "ExitCode" => 0 } })
      allow(local_backend).to receive(:exec_in_container) do |_container, command, **_options|
        unless command == Runners::ManagedCredentialLifecycle.rotation_read_command("codex")
          File.open(lockfile, File::WRONLY | File::CREAT, 0o600) do |other_session|
            expect(other_session.flock(File::LOCK_EX | File::LOCK_NB)).to be_truthy
          end
        end
        [ [], [], 0 ]
      end

      svc.execute([ "codex", "exec", "prompt" ])
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009
    it "harvests the materialized credential after selection changes without an execution lease" do
      authorize_harvest(credential)
      newer = create_codex_credential(token: valid_codex_auth)
      svc = build_service(credential: newer)
      allow(svc).to receive(:subscription_auth_lock_timeout).and_return(5)
      allow(container).to receive(:exec) do |_command, **_options, &stream|
        stream&.call(:stdout, "done\n")
        [ [ "done\n" ], [], 0 ]
      end
      allow(container).to receive(:info).and_return({ "State" => { "Running" => true, "ExitCode" => 0 } })
      encoded = Base64.strict_encode64(rotated_codex_auth)
      allow(local_backend).to receive(:exec_in_container).and_return([ [ encoded ], [], 0 ])

      svc.execute([ "codex", "exec", "prompt" ])

      expect(RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "lease")).to be_empty
      expect(JSON.parse(credential.reload.token).dig("tokens", "refresh_token")).to eq("v1.rotated-refresh-token")
      expect(newer.reload.token).to eq(valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009
    it "does not switch a managed container to host writeback after revocation" do
      authorize_harvest(credential)
      credential.revoke!
      svc = build_service
      allow(svc).to receive(:subscription_auth_lock_timeout).and_return(5)
      allow(svc).to receive(:sync_codex_auth_file_to_source!)
      allow(container).to receive_messages(
        exec: [ [], [], 0 ],
        info: { "State" => { "Running" => true, "ExitCode" => 0 } }
      )
      allow(local_backend).to receive(:exec_in_container).and_return([ [], [], 0 ])

      svc.execute([ "codex", "exec", "prompt" ])

      expect(svc).not_to have_received(:sync_codex_auth_file_to_source!)
      expect(RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "lease")).to be_empty
      expect(RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "harvest").last.failure_reason)
        .to eq("materialization_stale")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009
    it "refuses a host-forwarded materialization" do
      RunnerAuthMaterialization.create!(
        account: account, project: project, agent_run: agent_run,
        runner_key: "codex", auth_source: "host_forwarded", container_id: container.id,
        materialized_at: Time.current
      )
      svc = build_service(credential: credential)

      expect(local_backend).not_to receive(:exec_in_container)
      svc.send(:harvest_codex_managed_credential!)

      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "harvest").last
      expect(attempt).to have_attributes(auth_source: "host_forwarded", result: "skipped", failure_reason: "materialization_not_managed")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009
    it "uses persisted provenance after worker reconstruction" do
      authorize_harvest(credential)
      reconstructed = build_service(credential: create_codex_credential(token: valid_codex_auth))
      encoded = Base64.strict_encode64(rotated_codex_auth)
      allow(local_backend).to receive(:exec_in_container).and_return([ [ encoded ], [], 0 ])

      reconstructed.send(:harvest_codex_managed_credential!)

      expect(JSON.parse(credential.reload.token).dig("tokens", "refresh_token")).to eq("v1.rotated-refresh-token")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009
    it "refuses a replacement container without its own provenance" do
      authorize_harvest(credential)
      replacement = instance_double(Docker::Container, id: "replacement-container")
      svc = build_service(credential: credential, container: replacement)

      expect(local_backend).not_to receive(:exec_in_container)
      svc.send(:harvest_codex_managed_credential!)

      expect(RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "harvest").last.failure_reason).to eq("materialization_unconfirmed")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009
    it "skips repeated harvest after the first write changes the generation" do
      authorize_harvest(credential)
      encoded = Base64.strict_encode64(rotated_codex_auth)
      allow(local_backend).to receive(:exec_in_container).once.and_return([ [ encoded ], [], 0 ])
      svc = build_service(credential: credential)

      svc.send(:harvest_codex_managed_credential!)
      repeated = svc.send(:harvest_codex_managed_credential!)

      expect(repeated.performed?).to be(false)
      expect(RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "harvest").last.failure_reason).to eq("materialization_stale")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009
    it "refuses a revoked or changed managed generation" do
      authorize_harvest(credential)
      credential.revoke!
      svc = build_service(credential: credential)

      expect(local_backend).not_to receive(:exec_in_container)
      svc.send(:harvest_codex_managed_credential!)

      expect(RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "harvest").last.failure_reason).to eq("materialization_stale")
    end
  end

  describe "per-credential lease serialization (AC3)" do
    let(:credential) { create_codex_credential(token: valid_codex_auth) }

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "does not mistake a caller's rescued error for a failed execution" do
      svc = lease_service
      reset_lockfile(svc)
      allow(svc).to receive(:harvest_codex_managed_credential!).and_raise(IOError, "harvest unavailable")

      begin
        raise ArgumentError, "caller recovered"
      rescue ArgumentError
        expect do
          svc.send(:with_codex_session_harvest, Struct.new(:auth_source).new("managed")) { :ran }
        end.to raise_error(IOError, "harvest unavailable")
      end
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "preserves cancellation when harvest also raises" do
      svc = lease_service
      reset_lockfile(svc)
      allow(svc).to receive(:harvest_codex_managed_credential!).and_raise(IOError, "harvest unavailable")

      expect do
        svc.send(:with_codex_session_harvest, Struct.new(:auth_source).new("managed")) { raise Interrupt, "execution interrupted" }
      end.to raise_error(Interrupt, "execution interrupted")
      expect(svc).to have_received(:harvest_codex_managed_credential!).once
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "preserves the execution failure when cleanup diagnostics cannot be recorded" do
      svc = lease_service
      reset_lockfile(svc)
      executing = false
      allow(svc).to receive(:log_system).and_wrap_original do |original, *args, **kwargs|
        raise ActiveRecord::ConnectionNotEstablished, "diagnostics unavailable" if executing

        original.call(*args, **kwargs)
      end
      allow(svc).to receive(:harvest_codex_managed_credential!).and_raise(IOError, "harvest unavailable")

      expect do
        svc.send(:with_codex_session_harvest, Struct.new(:auth_source).new("managed")) do
          executing = true
          raise Containers::Provision::TimeoutError, "execution timed out"
        end
      end.to raise_error(Containers::Provision::TimeoutError, "execution timed out") do |error|
        expect(error.cause).to be_nil
      end
    end

    it "preserves the execution error when lease cleanup also fails" do
      svc = lease_service
      reset_lockfile(svc)
      allow(svc).to receive(:harvest_codex_managed_credential!).and_raise(IOError, "harvest unavailable")

      expect do
        svc.send(:with_codex_session_harvest, Struct.new(:auth_source).new("managed")) { raise Containers::Provision::TimeoutError, "execution timed out" }
      end.to raise_error(Containers::Provision::TimeoutError, "execution timed out")
    end


    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "does not execute when the managed lease times out" do
      svc = lease_service
      allow(svc).to receive(:acquire_lock_with_timeout).and_return(false)
      executed = false

      expect do
        svc.send(:with_codex_managed_auth_lock) { executed = true }
      end.to raise_error(Containers::Provision::ProvisionError, /credential lease/) do |error|
        expect(error.class.name).to eq("Containers::Provision::ManagedCredentialBusyError")
      end

      expect(executed).to be(false)
      expect(svc).not_to have_received(:harvest_codex_managed_credential!)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "harvests rotations before releasing the lease when execution raises" do
      svc = lease_service
      reset_lockfile(svc)

      expect do
        svc.send(:with_codex_session_harvest, Struct.new(:auth_source).new("managed")) { raise IOError, "connection lost" }
      end.to raise_error(IOError, "connection lost")

      expect(svc).to have_received(:harvest_codex_managed_credential!).once
    end

    def lease_service(stub_lease_recorder: true)
      svc = build_service(credential: credential)
      allow(svc).to receive_messages(
        codex_managed_runner_credential: credential,
        subscription_auth_lock_timeout: 5
      )
      allow(svc).to receive(:record_codex_lease_attempt!) if stub_lease_recorder
      allow(svc).to receive(:harvest_codex_managed_credential!)
      svc
    end

    it "keys the lease lockfile on the credential id" do
      other = create_codex_credential(token: valid_codex_auth)
      svc_a = build_service(credential: credential)
      svc_b = build_service(credential: other)

      expect(svc_a.send(:codex_managed_auth_lockfile_path)).not_to eq(svc_b.send(:codex_managed_auth_lockfile_path))
    end

    it "serializes concurrent login preparation sharing the same credential" do
      svc = lease_service
      reset_lockfile(svc)

      intervals = []
      mutex = Mutex.new
      run_critical_section = -> {
        start_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        sleep 0.3
        end_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        mutex.synchronize { intervals << [ start_at, end_at ] }
      }
      threads = Array.new(2) do
        Thread.new { svc.send(:with_codex_managed_auth_lock) { run_critical_section.call } }
      end
      threads.each(&:join)

      sorted = intervals.sort_by(&:first)
      expect(sorted.size).to eq(2)
      # The second interval must start after the first ends (no overlap).
      expect(sorted[1][0]).to be >= sorted[0][1]
    end

    it "records a managed lease telemetry row when the lock is acquired" do
      svc = lease_service(stub_lease_recorder: false)
      reset_lockfile(svc)

      svc.send(:with_codex_managed_auth_lock) { :ran }

      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "lease").last
      expect(attempt).not_to be_nil
      expect(attempt.auth_source).to eq("managed")
      expect(attempt.materialization_mode).to eq("native_file")
      expect(attempt.lease_state).to eq("acquired")
      expect(attempt.runner_credential).to eq(credential)
    end

    def reset_lockfile(svc)
      lockfile = svc.send(:codex_managed_auth_lockfile_path)
      File.delete(lockfile) if File.exist?(lockfile)
    end
  end

  describe "refresh-before-run (server-side, gated on agent-harness)" do
    let(:credential) { create_codex_credential(token: valid_codex_auth, expires_at: 1.minute.from_now) }

    # @spec SUBSCRIPTION-RUNNER-AUTH-006
    it "records a refresh telemetry row and skips when the upstream exchange is unsupported" do
      svc = build_service(credential: credential)
      allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:codex).and_return(false)

      outcome = svc.send(:refresh_codex_managed_credential_if_needed!, provision: true)

      expect(outcome).to be(false)
      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "refresh").last
      expect(attempt).not_to be_nil
      expect(attempt.auth_source).to eq("managed")
      expect(attempt.result).to eq("refresh_failed").or(eq("skipped"))
    end

    it "persists a refreshed token when the exchange returns new state" do
      svc = build_service(credential: credential)
      allow(svc).to receive_messages(
        codex_managed_runner_credential: credential,
        codex_refresh_exchange_supported?: true
      )
      refreshed = JSON.parse(valid_codex_auth)
      refreshed["tokens"]["access_token"] = fresh_codex_access_token(account_id: refreshed.fetch("tokens").fetch("account_id"))
      stub_codex_harness_exchange(refreshed)

      svc.send(:refresh_codex_managed_credential_if_needed!, provision: true)

      parsed = JSON.parse(credential.reload.token)
      expect(parsed["tokens"]["access_token"]).to eq(refreshed.fetch("tokens").fetch("access_token"))
    end

    it "does not brick the credential when the refresh response is not a Codex auth" do
      svc = build_service(credential: credential)
      allow(svc).to receive_messages(
        codex_managed_runner_credential: credential,
        codex_refresh_exchange_supported?: true
      )
      credential.update!(revoked_at: 1.hour.ago)
      original_token = credential.token
      stub_codex_harness_exchange({ "error" => "invalid_grant", "error_description" => "bad refresh token" })

      svc.send(:refresh_codex_managed_credential_if_needed!, provision: true)

      expect(credential.reload.token).to eq(original_token)
      # The old code cleared revoked_at on any response; the fix leaves it intact.
      expect(credential.reload.revoked_at).to be_within(1.second).of(1.hour.ago)
      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "refresh").last
      expect(attempt.result).to eq("refresh_failed")
    end

    it "rejects a refresh response that carries no access token" do
      svc = build_service(credential: credential)
      allow(svc).to receive_messages(
        codex_managed_runner_credential: credential,
        codex_refresh_exchange_supported?: true
      )
      original_token = credential.token
      refresh_only = JSON.parse(valid_codex_auth)
      refresh_only["tokens"].delete("access_token")
      stub_codex_harness_exchange(refresh_only)

      svc.send(:refresh_codex_managed_credential_if_needed!, provision: true)

      expect(credential.reload.token).to eq(original_token)
      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "refresh").last
      expect(attempt.result).to eq("refresh_failed")
    end
  end

  describe "managed Codex on remote Docker" do
    let(:credential) { create_codex_credential(token: valid_codex_auth) }
    let(:svc) { build_service(backend: remote_backend, credential: credential) }

    # @spec SUBSCRIPTION-RUNNER-AUTH-001 SUBSCRIPTION-RUNNER-AUTH-002
    it "materializes and harvests the selected credential without host paths" do
      written = {}
      allow(svc).to receive(:write_container_file) { |path, content| written[path] = content }
      allow(svc).to receive(:refresh_codex_managed_credential!).and_return(nil)
      allow(svc).to receive(:seed_codex_managed_config!)
      allow(svc).to receive(:seed_codex_notify_hook!)
      rotated = JSON.parse(valid_codex_auth)
      rotated["tokens"]["refresh_token"] = "v1.remote-rotated-refresh"
      encoded = Base64.strict_encode64(JSON.generate(rotated))
      allow(remote_backend).to receive(:exec_in_container).and_return([ [ encoded ], [], 0 ])

      result = Runners::SubscriptionAuthEligibility.call(
        backend: remote_backend,
        auth_source: Runners::SubscriptionAuthEligibility::AuthSource.new(
          runner_key: "codex", auth_mode: :managed, credential_state: :active
        )
      )
      expect(result).to be_eligible
      svc.send(:seed_codex_credentials!)
      expect(JSON.parse(written.fetch("/home/agent/.codex/auth.json"))).to eq(JSON.parse(valid_codex_auth))
      expect(svc.send(:harvest_codex_managed_credential!)).to be_performed
      expect(JSON.parse(credential.reload.token).dig("tokens", "refresh_token")).to eq("v1.remote-rotated-refresh")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects a remote rotation for a different subscription account" do
      authorize_harvest(credential)
      rotated = JSON.parse(valid_codex_auth)
      rotated["tokens"]["account_id"] = "another-subscription-account"
      rotated["tokens"]["refresh_token"] = "v1.other-refresh"
      encoded = Base64.strict_encode64(JSON.generate(rotated))
      allow(remote_backend).to receive(:exec_in_container).and_return([ [ encoded ], [], 0 ])

      result = svc.send(:harvest_codex_managed_credential!)

      expect(result).not_to be_performed
      expect(result.reason).to eq("rotated_credential_identity_mismatch")
      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    [ nil, "", 123, [] ].each do |invalid_identity|
      # @spec SUBSCRIPTION-RUNNER-AUTH-002
      it "rejects a remote rotation with invalid account identity #{invalid_identity.inspect}" do
        authorize_harvest(credential)
        rotated = JSON.parse(valid_codex_auth)
        rotated["tokens"]["account_id"] = invalid_identity
        rotated["tokens"]["refresh_token"] = "v1.remote-refresh"
        encoded = Base64.strict_encode64(JSON.generate(rotated))
        allow(remote_backend).to receive(:exec_in_container).and_return([ [ encoded ], [], 0 ])

        result = svc.send(:harvest_codex_managed_credential!)

        expect(result).not_to be_performed
        expect(result.reason).to eq("rotated_credential_identity_mismatch")
        expect(credential.reload.token).to eq(valid_codex_auth)
      end
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects an API-key billing substitution in remote subscription writeback" do
      authorize_harvest(credential)
      rotated = JSON.parse(valid_codex_auth)
      rotated["OPENAI_API_KEY"] = "synthetic-other-billing-key"
      rotated["tokens"]["refresh_token"] = "v1.remote-refresh"
      encoded = Base64.strict_encode64(JSON.generate(rotated))
      allow(remote_backend).to receive(:exec_in_container).and_return([ [ encoded ], [], 0 ])

      result = svc.send(:harvest_codex_managed_credential!)

      expect(result).not_to be_performed
      expect(result.reason).to eq("rotated_credential_billing_mismatch")
      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-001
    it "rejects unusable managed credentials on a remote backend" do
      %i[expired revoked refresh_failed].each do |state|
        result = Runners::SubscriptionAuthEligibility.call(
          backend: remote_backend,
          auth_source: Runners::SubscriptionAuthEligibility::AuthSource.new(
            runner_key: "codex", auth_mode: :managed, credential_state: state
          )
        )
        expect(result).to be_ineligible
      end
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects the run instead of switching to proxy auth when the pre-run refresh fails" do
      near_expiry = create_codex_credential(token: valid_codex_auth, expires_at: 2.minutes.from_now)
      agent_run.update!(runner: create(:runner, user: project.created_by, runner_key: "codex"))
      refresh_failed_service = build_service(backend: remote_backend, credential: near_expiry)
      allow(refresh_failed_service).to receive(:seed_codex_config!)
      allow(refresh_failed_service).to receive(:seed_codex_managed_config!)
      allow(refresh_failed_service).to receive(:seed_codex_notify_hook!)
      allow(refresh_failed_service).to receive(:write_container_file)
      stub_codex_harness_exchange({ "error" => "invalid_grant", "error_description" => "refresh token rejected" })

      expect { refresh_failed_service.send(:seed_codex_credentials!) }
        .to raise_error(Containers::Provision::ManagedCredentialRefreshFailedError, /refresh failed/)

      expect(refresh_failed_service).not_to have_received(:seed_codex_config!)
      expect(refresh_failed_service).not_to have_received(:write_container_file)
      expect(near_expiry.reload.token).to eq(valid_codex_auth)
      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "materialization").last
      expect(attempt).to have_attributes(
        auth_source: "managed",
        result: "refresh_failed",
        failure_reason: "credential_refresh_failed",
        runner_credential: near_expiry
      )
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects the run instead of switching to proxy auth when managed auth cannot materialize" do
      malformed_credential = create_codex_credential(token: '{"unexpected":true}')
      agent_run.update!(runner: create(:runner, user: project.created_by, runner_key: "codex"))
      malformed_service = build_service(backend: remote_backend, credential: malformed_credential)
      allow(malformed_service).to receive(:seed_codex_config!)
      allow(malformed_service).to receive(:write_container_file)

      expect { malformed_service.send(:seed_codex_credentials!) }
        .to raise_error(Containers::Provision::ManagedCredentialRefreshFailedError, /refresh failed/)

      expect(malformed_service).not_to have_received(:seed_codex_config!)
      expect(malformed_service).not_to have_received(:write_container_file)
      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "materialization").last
      expect(attempt).to have_attributes(
        auth_source: "managed",
        result: "refresh_failed",
        failure_reason: "materialization_unsupported",
        runner_credential: malformed_credential
      )
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "falls through to proxy auth when a different selected runner cannot materialize Codex" do
      near_expiry = create_codex_credential(token: valid_codex_auth, expires_at: 2.minutes.from_now)
      agent_run.update!(runner: create(:runner, user: project.created_by, runner_key: "claude"))
      refresh_failed_service = build_service(backend: remote_backend, credential: near_expiry)
      allow(refresh_failed_service).to receive(:seed_codex_config!)
      allow(refresh_failed_service).to receive(:seed_codex_notify_hook!)
      allow(refresh_failed_service).to receive(:write_container_file)
      stub_codex_harness_exchange({ "error" => "invalid_grant", "error_description" => "refresh token rejected" })

      expect { refresh_failed_service.send(:seed_codex_credentials!) }.not_to raise_error

      expect(refresh_failed_service).to have_received(:seed_codex_config!)
      expect(refresh_failed_service).not_to have_received(:write_container_file)
      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "materialization").last
      expect(attempt).to have_attributes(auth_source: "api_key_proxy", result: "materialized")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "falls through to proxy auth when a project-only warm pool cannot materialize Codex" do
      near_expiry = create_codex_credential(token: valid_codex_auth, expires_at: 2.minutes.from_now)
      refresh_failed_service = build_service(
        backend: remote_backend,
        credential: near_expiry,
        agent_run: nil
      )
      allow(refresh_failed_service).to receive(:seed_codex_config!)
      allow(refresh_failed_service).to receive(:seed_codex_notify_hook!)
      allow(refresh_failed_service).to receive(:write_container_file)
      stub_codex_harness_exchange({ "error" => "invalid_grant", "error_description" => "refresh token rejected" })

      expect { refresh_failed_service.send(:seed_codex_credentials!) }.not_to raise_error

      expect(refresh_failed_service).to have_received(:seed_codex_config!)
      expect(refresh_failed_service).not_to have_received(:write_container_file)
      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "materialization").last
      expect(attempt).to have_attributes(auth_source: "api_key_proxy", result: "materialized")
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "still materializes a near-expiry credential whose pre-run refresh succeeds" do
      near_expiry = create_codex_credential(token: valid_codex_auth, expires_at: 2.minutes.from_now)
      refreshed_service = build_service(backend: remote_backend, credential: near_expiry)
      written = {}
      allow(refreshed_service).to receive(:write_container_file) { |path, content| written[path] = content }
      allow(refreshed_service).to receive(:seed_codex_managed_config!)
      allow(refreshed_service).to receive(:seed_codex_notify_hook!)
      refreshed = JSON.parse(valid_codex_auth)
      refreshed["tokens"]["access_token"] = fresh_codex_access_token(account_id: refreshed.fetch("tokens").fetch("account_id"))
      stub_codex_harness_exchange(refreshed)

      refreshed_service.send(:seed_codex_credentials!)

      expect(JSON.parse(written.fetch("/home/agent/.codex/auth.json")).dig("tokens", "access_token"))
        .to eq(refreshed.fetch("tokens").fetch("access_token"))
      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "materialization").last
      expect(attempt).to have_attributes(auth_source: "managed", result: "materialized")
      expect(RunnerAuthMaterialization.last).to have_attributes(
        runner_credential: near_expiry, auth_source: "managed", container_id: container.id
      )
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects the run when provenance cannot bind the materialized generation" do
      conflicting = create_codex_credential(token: valid_codex_auth)
      agent_run.update!(runner: create(:runner, user: project.created_by, runner_key: "codex"))
      RunnerAuthMaterialization.create!(
        account: account, project: project, agent_run: agent_run,
        runner_credential: conflicting, runner_key: "codex", auth_source: "managed",
        container_id: container.id, credential_updated_at: 1.hour.ago,
        materialized_at: Time.current
      )
      provenance_service = build_service(backend: remote_backend, credential: credential)
      allow(provenance_service).to receive(:write_container_file)
      allow(provenance_service).to receive(:seed_codex_managed_config!)
      allow(provenance_service).to receive(:refresh_codex_managed_credential!).and_return(nil)

      expect { provenance_service.send(:seed_codex_credentials!) }
        .to raise_error(Containers::Provision::ManagedCredentialRefreshFailedError, /provenance conflicted/)

      attempt = RunnerAuthAttempt.where(runner_key: "codex", attempt_stage: "materialization").last
      expect(attempt).to have_attributes(
        auth_source: "managed",
        result: "refresh_failed",
        failure_reason: "materialization_provenance_conflict"
      )
    end
  end
end
