# frozen_string_literal: true

require "open3"
require "rails_helper"
require "socket"
require "tmpdir"
require "timeout"

RSpec.describe Containers::StandaloneTextExecutor do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:runner) { create(:runner, user: user, runner_key: "codex") }
  let(:backend) { instance_double(Containers::Backends::LocalDocker) }
  let(:container) { instance_double(Docker::Container) }
  let(:agent_owner) { "1001:1001\n" }
  let(:transport_state) { { inputs: [] } }

  def captured_inputs
    transport_state[:inputs]
  end

  before do
    allow(Containers).to receive(:backend).and_return(backend)
    allow(backend).to receive_messages(remote?: false, get_container: container)
    allow(container).to receive_messages(id: "standalone-text-container", info: { "Config" => { "Env" => [] } })
    allow(NetworkPolicy).to receive(:ensure_network!)
    allow(backend).to receive_messages(create_container: container, start_container: true,
      stop_container: true, delete_container: true)
    allow(backend).to receive(:exec_in_container).with(container,
      [ "/bin/sh", "-ec", "chown agent:agent /home/agent && stat -c '%u:%g' /home/agent" ],
      hash_including(user: "root"))
      .and_return([ [ agent_owner ], [], 0 ])
    allow(backend).to receive(:exec_in_container_with_stdin) do |_selected, _command, **options|
      captured_inputs << options.fetch(:stdin).string
      capture_materialization(options)
      [ [], [], 0 ]
    end
  end

  def stub_text_exec
    allow(backend).to receive(:exec_in_container) do |selected, command, options = {}, &stream|
      next [ [ agent_owner ], [], 0 ] if options[:user] == "root"
      next [ [ transport_state[:receipt] ], [], 0 ] if command == [ "sh", "-lc", "cat /home/agent/.paid-standalone-credential" ]

      yield(selected, command, options, stream)
    end
    allow(backend).to receive(:exec_in_container_with_stdin) do |selected, command, **options, &stream|
      captured_inputs << options.fetch(:stdin).string
      capture_materialization(options)
      yield(selected, command, options, stream)
    end
  end

  def capture_materialization(options)
    encoded = Array(options[:Env]).find { |entry| entry.start_with?("PAID_CREDENTIAL_IDENTITY=") }
    identity = Containers::StandaloneTextCredential.verify(encoded.to_s.split("=", 2).last)
    return unless identity && identity[:credential_id]

    source = account.runner_credentials.find(identity.fetch(:credential_id))
    receipt = identity.slice(:account_id, :runner_id, :materialization_id)
      .merge(credential_id: source.id, credential_generation: source.updated_at.iso8601(6))
    transport_state[:receipt] = Rails.application.message_verifier("standalone-text-credential")
      .generate(receipt, purpose: "standalone-text-materialization")
  end

  def input_header_of(payload)
    JSON.parse(payload.split("\n", 2).first)
  end

  def text_options(inputs)
    inputs.find { |options| options.key?(:Env) }
  end

  def environment_bytes(environment)
    environment.sum { |name, value| name.bytesize + value.bytesize + 2 }
  end

  def captured_payload
    -> { captured_inputs.last }
  end

  def lost_lease_redis(renewal_attempted)
    instance_double(Redis, set: true).tap do |redis|
      allow(redis).to receive(:eval) do |script, **|
        next 1 if script == Runners::ManagedCredentialLifecycle::SharedManagedAuthLease::RELEASE_SCRIPT
        next 0 if script == Runners::ManagedCredentialLifecycle::SharedManagedAuthLease::CHECK_SCRIPT

        renewal_attempted << true
        0
      end
    end
  end

  def with_credential_server(payload)
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      socket = server.accept
      loop do
        line = socket.gets
        break if line.nil? || line == "\r\n"
      end
      body = payload.to_json
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
    ensure
      socket&.close
      server.close
    end
    yield "http://127.0.0.1:#{server.addr[1]}"
  ensure
    server.close unless server.closed?
    thread&.join
  end

  # @spec LLM-ROUTING-014
  it "distinguishes a killed child from a program that exits with numeric status 247" do
    Dir.mktmpdir("paid-process-diagnostic", "/tmp") do |directory|
      [ [ "import os,signal; os.kill(os.getpid(),signal.SIGKILL)", -9, 9 ],
        [ "raise SystemExit(247)", 247, nil ] ].each_with_index do |(command, child_code, signal), index|
        path = File.join(directory, "receipt-#{index}.json")
        header = { command: [ "python3", "-c", command ], stdin_bytes: 0, preparation: [], diagnostic_path: path }.to_json
        stdout, _stderr, status = Open3.capture3(
          { "PAID_MAX_OUTPUT_BYTES" => "4096", "PAID_CREDENTIAL_IDENTITY" => nil },
          "python3", "-c", described_class::MATERIALIZE_COMMAND, stdin_data: header + "\n")

        expect(status.exitstatus).to eq(247)
        expect(stdout).to be_empty
        expect(JSON.parse(File.read(path))).to include("process_exit_code" => child_code, "termination_signal" => signal)
      end
    end
  end

  context "with managed Claude native credentials" do # @spec SUBSCRIPTION-RUNNER-AUTH-022
    let(:runner) { create(:runner, user:, runner_key: "claude", auth_type: "subscription") }
    let(:native) do
      JSON.generate("claudeAiOauth" => { "accessToken" => "access", "refreshToken" => "refresh",
        "expiresAt" => 8.hours.from_now.iso8601 })
    end
    let!(:credential) { create(:runner_credential, account:, runner:, token: native, expires_at: 8.hours.from_now) }
    let(:rotated) do
      JSON.generate("claudeAiOauth" => { "accessToken" => "new-access", "refreshToken" => "new-refresh",
        "expiresAt" => 9.hours.from_now.iso8601 })
    end

    before do
      allow(Runners::ManagedCredentialLifecycle).to receive(:managed_auth_redis)
        .and_return(instance_double(Redis, set: true, eval: 1))
    end

    it "harvests before releasing the execution lease and pins proxy materialization" do
      allow(Containers::StandaloneTextCredential).to receive(:issue).and_call_original
      stub_text_exec do |_selected, command, _options|
        if command == Runners::ManagedCredentialLifecycle.rotation_read_command("claude")
          [ [ Base64.strict_encode64(rotated) ], [], 0 ]
        else
          [ [], [], 0 ]
        end
      end
      executor = described_class.new(account:, runner:, timeout: 30)
      executor.execute([ "claude", "-p", "hello" ])
      expect(Containers::StandaloneTextCredential).to have_received(:issue).with(hash_including(credential:))
      expect(credential.reload.token).to eq(rotated)
      executor.close
    ensure
      executor&.close
    end

    it "passes only the remaining request budget to native renewal" do
      credential.update!(expires_at: 1.minute.ago)
      allow(Runners::ManagedCredentialLifecycle).to receive(:refresh_if_near_expiry!) do |selected, **options|
        expect(options.fetch(:timeout)).to be_between(0, 5)
        selected.update!(expires_at: 8.hours.from_now)
        :refreshed
      end
      stub_text_exec { [ [], [], 0 ] }
      executor = described_class.new(account:, runner:, timeout: 10,
        deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10)

      executor.execute([ "claude", "-p", "hello" ])

      expect(Runners::ManagedCredentialLifecycle).to have_received(:refresh_if_near_expiry!)
        .with(credential, hash_including(runner_key: "claude", lease_held: true, timeout: be_between(0, 5)))
    ensure
      executor&.close
    end

    it "preserves a reconnect that arrives during execution" do
      stub_text_exec do |_selected, command, _options|
        if command == Runners::ManagedCredentialLifecycle.rotation_read_command("claude")
          [ [ Base64.strict_encode64(rotated) ], [], 0 ]
        else
          credential.update!(token: "new-login")
          [ [], [], 0 ]
        end
      end
      executor = described_class.new(account:, runner:, timeout: 30)
      executor.execute([ "claude", "-p", "hello" ])
      expect(credential.reload.token).to eq("new-login")
    ensure
      executor&.close
    end

    it "aborts before harvesting when the execution lease expires" do
      renewal_attempted = Queue.new
      allow(Runners::ManagedCredentialLifecycle).to receive(:managed_auth_redis)
        .and_return(lost_lease_redis(renewal_attempted))
      stub_const("#{Runners::ManagedCredentialLifecycle}::CLAUDE_LEASE_RENEW_INTERVAL_SECONDS", 0)
      rotation_read = false
      stub_text_exec do |_selected, command, _options|
        if command == Runners::ManagedCredentialLifecycle.rotation_read_command("claude")
          rotation_read = true
        else
          renewal_attempted.pop
        end
        [ [], [], 0 ]
      end
      executor = described_class.new(account:, runner:, timeout: 30)

      expect { executor.execute([ "claude", "-p", "hello" ]) }
        .to raise_error(Runners::ManagedCredentialLifecycle::CredentialLeaseLostError)
      expect(rotation_read).to be(false)
      expect(credential.reload.token).to eq(native)
    ensure
      executor&.close
    end
  end

  # @spec LLM-ROUTING-014 LLM-ROUTING-016
  it "collects bounded failure diagnostics before cleanup without changing exit 247" do
    receipt = { exec_exit_code: 247, process_exit_code: -9, termination_signal: 9,
      oom_killed: true, memory_peak_bytes: 1_073_741_824, memory_limit_bytes: 1_073_741_824,
      memory_baseline_bytes: 12_345, memory_observed_peak_anon_bytes: 900_000,
      memory_observed_peak_file_bytes: 80_000, memory_observed_peak_shmem_bytes: 7_000,
      command_bytes: 123, argv_bytes: 123, environment_bytes: 456, preparation_bytes: 456, stdin_bytes: 789,
      secret: "must not escape" }.to_json
    stub_text_exec do |_selected, command, _options, _stream|
      command.include?(described_class::READ_DIAGNOSTIC) ? [ [ receipt ], [], 0 ] : [ [], [], 247 ]
    end
    executor = described_class.new(account: account, runner: runner, timeout: 30)

    result = executor.execute([ "provider", "request" ])

    expect(result.exit_code).to eq(247)
    expect(executor.diagnostics).to include(diagnostic_status: "available", process_exit_code: -9,
      termination_signal: 9, oom_killed: true, memory_limit_bytes: 1_073_741_824,
      memory_baseline_bytes: 12_345, memory_observed_peak_anon_bytes: 900_000,
      command_bytes: 123, argv_bytes: 123, environment_bytes: 456, preparation_bytes: 456, stdin_bytes: 789)
    expect(executor.diagnostics.to_json).not_to include("secret", "must not escape")
    executor.close
    expect(backend).to have_received(:delete_container).with(container, force: true)
  end

  # @spec LLM-ROUTING-016
  it "records bounded cgroup component observations and input sizes without content" do
    Dir.mktmpdir("paid-process-diagnostic", "/tmp") do |directory|
      path = File.join(directory, "receipt.json")
      header = { command: [ "python3", "-c", "raise SystemExit(247)" ], command_bytes: 33, argv_bytes: 33,
        environment_bytes: 27, stdin_bytes: 3,
        preparation_bytes: 8, preparation: [ { path: "/tmp/input", content: "prepared", mode: 0o600 } ], diagnostic_path: path }.to_json
      _stdout, _stderr, status = Open3.capture3(
        { "PAID_MAX_OUTPUT_BYTES" => "4096", "PAID_CREDENTIAL_IDENTITY" => nil },
        "python3", "-c", described_class::MATERIALIZE_COMMAND, stdin_data: header + "\nabc")

      receipt = JSON.parse(File.read(path))
      nullable_memory_bytes = be_nil.or(be_an(Integer).and(be >= 0))
      expected_environment_bytes = environment_bytes(ENV.to_h.except("PAID_CREDENTIAL_URL", "PAID_CREDENTIAL_IDENTITY", "PAID_MAX_OUTPUT_BYTES"))
      expect(status.exitstatus).to eq(247)
      expect(receipt).to include("stdin_bytes" => 3, "command_bytes" => 33, "argv_bytes" => 33,
        "environment_bytes" => expected_environment_bytes, "preparation_bytes" => 8)
      expect(receipt).to include("memory_baseline_bytes" => nullable_memory_bytes,
        "memory_observed_peak_anon_bytes" => nullable_memory_bytes,
        "memory_observed_peak_file_bytes" => nullable_memory_bytes,
        "memory_observed_peak_shmem_bytes" => nullable_memory_bytes)
      expect(receipt.to_json).not_to include("prepared", "abc", "raise SystemExit")
    end
  end

  # @spec CONTAINER-RUNTIME-077
  it "records the final materialized child environment size without its values" do
    Dir.mktmpdir("paid-process-diagnostic", "/tmp") do |directory|
      path = File.join(directory, "receipt.json")
      materialized = { "PROVIDER_API_KEY" => "materialized-secret" }
      with_credential_server("env" => materialized) do |url|
        header = { command: [ "python3", "-c", "raise SystemExit(247)" ], command_bytes: 33,
          argv_bytes: 36, stdin_bytes: 0, preparation_bytes: 0, preparation: [], diagnostic_path: path }.to_json
        execution_env = ENV.to_h.merge("PAID_CREDENTIAL_URL" => url, "PAID_CREDENTIAL_IDENTITY" => "identity",
          "PAID_MAX_OUTPUT_BYTES" => "4096").merge(materialized)
          .except("PAID_CREDENTIAL_URL", "PAID_CREDENTIAL_IDENTITY", "PAID_MAX_OUTPUT_BYTES")

        _stdout, _stderr, status = Open3.capture3(
          { "PAID_CREDENTIAL_URL" => url, "PAID_CREDENTIAL_IDENTITY" => "identity", "PAID_MAX_OUTPUT_BYTES" => "4096" },
          "python3", "-c", described_class::MATERIALIZE_COMMAND, stdin_data: header + "\n"
        )

        receipt = JSON.parse(File.read(path))
        expect(status.exitstatus).to eq(247)
        expect(receipt.fetch("environment_bytes")).to eq(environment_bytes(execution_env))
        expect(receipt.to_json).not_to include("materialized-secret")
      end
    end
  end

  # @spec CONTAINER-RUNTIME-077
  it "measures child environment bytes that are not valid UTF-8" do
    Dir.mktmpdir("paid-process-diagnostic", "/tmp") do |directory|
      path = File.join(directory, "receipt.json")
      header = { command: [ "python3", "-c", "raise SystemExit(247)" ], command_bytes: 33,
        argv_bytes: 36, stdin_bytes: 0, preparation_bytes: 0, preparation: [], diagnostic_path: path }.to_json
      launcher = <<~PYTHON
        import os, subprocess, sys
        os.environb[b"BINARY_VALUE"] = b"\\xff"
        result = subprocess.run([sys.executable, "-c", sys.argv[1]], input=sys.argv[2] + "\\n", text=True)
        raise SystemExit(result.returncode)
      PYTHON

      _stdout, _stderr, status = Open3.capture3(
        { "PAID_MAX_OUTPUT_BYTES" => "4096", "PAID_CREDENTIAL_IDENTITY" => nil },
        "python3", "-c", launcher, described_class::MATERIALIZE_COMMAND, header
      )

      expect(status.exitstatus).to eq(247)
      expect(JSON.parse(File.read(path)).fetch("environment_bytes")).to be_positive
    end
  end

  # @spec LLM-ROUTING-014
  it "preserves the original failure when diagnostic collection times out" do
    stub_text_exec do |_selected, command, _options, _stream|
      raise Docker::Error::TimeoutError, "private backend diagnostic" if command.include?(described_class::READ_DIAGNOSTIC)

      [ [], [], 247 ]
    end
    executor = described_class.new(account: account, runner: runner, timeout: 30)

    expect(executor.execute([ "provider" ]).exit_code).to eq(247)
    expect(executor.diagnostics).to eq(diagnostic_status: "unavailable")
  ensure
    executor&.close
  end

  # @spec LLM-ROUTING-014
  it "does not diagnose OOM from an ordinary exit code or an absent kernel observation" do
    receipt = { exec_exit_code: 247, process_exit_code: 247, termination_signal: nil }.to_json
    stub_text_exec do |_selected, command, _options, _stream|
      command.include?(described_class::READ_DIAGNOSTIC) ? [ [ receipt ], [], 0 ] : [ [], [], 247 ]
    end
    executor = described_class.new(account: account, runner: runner, timeout: 30)
    executor.execute([ "provider" ])

    expect(executor.diagnostics).to include(diagnostic_status: "available", process_exit_code: 247)
    expect(executor.diagnostics).not_to have_key(:termination_signal)
    expect(executor.diagnostics).not_to have_key(:oom_killed)
  ensure
    executor&.close
  end

  # @spec LLM-ROUTING-014
  it "does not spend another diagnostic allowance after the execution deadline" do
    now = 0.0
    stub_text_exec do |_selected, command, _options, _stream|
      raise "Diagnostic read exceeded deadline" if command.include?(described_class::READ_DIAGNOSTIC)

      now = 30.0
      [ [], [], 247 ]
    end
    executor = described_class.new(account: account, runner: runner, timeout: 30, clock: ->(*) { now })

    expect(executor.execute([ "provider" ]).exit_code).to eq(247)
    expect(executor.diagnostics).to eq(diagnostic_status: "deadline_exhausted")
  ensure
    executor&.close
  end

  # @spec LLM-ROUTING-014
  it "rejects oversized and malformed diagnostic receipts without masking failure" do
    [ "not json", "x" * 4097, { exec_exit_code: 247, process_exit_code: -8 }.to_json ].each do |receipt|
      stub_text_exec do |_selected, command, _options, _stream|
        command.include?(described_class::READ_DIAGNOSTIC) ? [ [ receipt ], [], 0 ] : [ [], [], 247 ]
      end
      executor = described_class.new(account: account, runner: runner, timeout: 30)

      expect(executor.execute([ "provider" ]).exit_code).to eq(247)
      expect(executor.diagnostics).to eq(diagnostic_status: "unavailable")
      executor.close
    end
  end

  # @spec LLM-ROUTING-014
  it "does not let diagnostic logging replace the original exit code" do
    stub_text_exec { [ [], [], 247 ] }
    allow(Rails.logger).to receive(:info).and_raise(IOError, "log unavailable")
    executor = described_class.new(account: account, runner: runner, timeout: 30)

    expect(executor.execute([ "provider" ]).exit_code).to eq(247)
  ensure
    executor&.close
  end

  # @spec LLM-ROUTING-014
  it "propagates cancellation during diagnostic collection" do
    stub_text_exec do |_selected, command, _options, _stream|
      raise AgentHarness::CancelledError, "cancelled" if command.include?(described_class::READ_DIAGNOSTIC)

      [ [], [], 247 ]
    end
    executor = described_class.new(account: account, runner: runner, timeout: 30)

    expect { executor.execute([ "provider" ]) }.to raise_error(AgentHarness::CancelledError)
    expect(backend).to have_received(:delete_container).with(container, force: true)
  end

  # @spec LLM-ROUTING-003 LLM-ROUTING-005
  it "uses a proxy identity to materialize subscription credentials inside the container" do
    payload = captured_payload
    allow(Containers::StandaloneTextCredential).to receive(:issue).and_return("scoped-identity")
    inputs = []
    stub_text_exec do |_c, _command, options = {}|
      inputs << options
      [ [], [], 0 ]
    end

    described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])

    expect(text_options(inputs).fetch(:Env)).to include("PAID_CREDENTIAL_IDENTITY=scoped-identity")
    expect(input_header_of(payload.call)).to include("command" => [ "codex", "exec", "hello" ])
    expect(text_options(inputs).fetch(:stdin)).to be_a(StringIO)
    expect(backend).to have_received(:exec_in_container).with(container,
      [ "/bin/sh", "-ec", "chown agent:agent /home/agent && stat -c '%u:%g' /home/agent" ], hash_including(user: "root", Privileged: true))
  end

  # @spec LLM-ROUTING-006
  it "streams request input while retaining a read-only root filesystem" do
    captured_payload
    stub_text_exec { [ [], [], 0 ] }

    described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])

    expect(backend).to have_received(:create_container).with(hash_including("HostConfig" => hash_including("ReadonlyRootfs" => true)))
    expect(input_header_of(captured_inputs.last)).to include("command" => [ "codex", "exec", "hello" ])
  end

  # @spec LLM-ROUTING-006
  it "does not start a command after provisioning consumes its deadline" do
    clock_values = [ 100.0, 102.0 ]
    executor = described_class.new(account: account, runner: runner, timeout: 30, deadline: 101.0,
      clock: ->(_) { clock_values.shift || 102.0 })

    expect { executor.execute([ "codex", "exec", "hello" ]) }.to raise_error(AgentHarness::TimeoutError)

    expect(backend).not_to have_received(:exec_in_container_with_stdin)
  end

  # @spec LLM-ROUTING-013
  it "reserves bounded cleanup time after slow setup before execution" do
    clock_values = [ 100.0, 154.0, 154.0 ]
    executor = described_class.new(account: account, runner: runner, timeout: 60, deadline: 160.0,
      clock: ->(_) { clock_values.shift || 154.0 })
    issued = nil
    allow(Containers::StandaloneTextCredential).to receive(:issue) do |**options|
      issued = options
      "scoped-identity"
    end

    executor.execute([ "codex", "exec", "hello" ])

    expect(backend).to have_received(:exec_in_container_with_stdin).with(container, anything,
      hash_including(wait: 1.0))
    expect(issued.fetch(:expires_in)).to eq(6.0)
  end

  # @spec LLM-ROUTING-013
  it "does not extend a credential identity past the candidate deadline" do
    now = 100.0
    executor = described_class.new(account: account, runner: runner, timeout: 60, deadline: 106.0,
      clock: ->(_) { now })
    issued = nil
    allow(Containers::StandaloneTextCredential).to receive(:issue) do |**options|
      issued = options
      now = 105.5
      "scoped-identity"
    end

    expect { executor.execute([ "codex", "exec", "hello" ]) }.to raise_error(AgentHarness::TimeoutError)

    expect(issued.fetch(:expires_in)).to eq(6.0)
    expect(backend).not_to have_received(:exec_in_container_with_stdin)
  end

  # @spec LLM-ROUTING-013
  it "passes the candidate's remaining deadline to every setup operation" do
    now = 100.0
    executor = described_class.new(account: account, runner: runner, timeout: 60, deadline: 107.0,
      clock: ->(_) { now })
    allow(backend).to receive(:start_container) { now = 101.0 }
    stub_text_exec { [ [], [], 0 ] }

    executor.execute([ "codex", "exec", "hello" ])

    expect(backend).to have_received(:create_container).with(anything, deadline: 7.0)
    expect(backend).to have_received(:start_container).with(container, deadline: 7.0)
    expect(backend).to have_received(:exec_in_container).with(container, anything,
      hash_including(user: "root", Privileged: true, deadline: a_value_within(0.1).of(6.0)))
  end

  # @spec LLM-ROUTING-013
  it "preserves cleanup allocation across network setup and upgraded execution" do
    executor = described_class.new(account: account, runner: runner, timeout: 60, deadline: 107.0,
      clock: ->(_) { 100.0 })
    stub_text_exec { [ [], [], 0 ] }

    executor.execute([ "codex", "exec", "hello" ])

    expect(NetworkPolicy).to have_received(:ensure_network!).with(
      network: NetworkPolicy::INFRA_NETWORK_NAME, backend: backend, deadline: 7.0
    )
    expect(backend).to have_received(:exec_in_container_with_stdin).with(container, anything,
      hash_including(wait: 2.0, deadline: 2.0))

    executor.close

    expect(backend).to have_received(:stop_container).with(container, timeout: 0, deadline: 7.0)
    expect(backend).to have_received(:delete_container).with(container, force: true, deadline: 7.0)
  end

  # @spec LLM-ROUTING-013
  it "supports the deadline contract when isolated text uses the Swarm backend" do
    swarm_backend = instance_double(Containers::Backends::Swarm, remote?: false, get_container: container)
    allow(Containers).to receive(:backend).and_return(swarm_backend)
    allow(swarm_backend).to receive_messages(create_container: container, start_container: true,
      stop_container: true, delete_container: true,
      exec_in_container: [ [ agent_owner ], [], 0 ], exec_in_container_with_stdin: [ [], [], 0 ])

    executor = described_class.new(account: account, runner: runner, timeout: 60, deadline: 107.0,
      clock: ->(_) { 100.0 })
    executor.execute([ "codex", "exec", "hello" ])
    executor.close

    expect(swarm_backend).to have_received(:create_container).with(anything, deadline: 7.0)
    expect(swarm_backend).to have_received(:start_container).with(container, deadline: 7.0)
    expect(swarm_backend).to have_received(:exec_in_container).with(container, anything,
      hash_including(user: "root", Privileged: true, deadline: a_value_within(0.1).of(7.0)))
    expect(swarm_backend).to have_received(:stop_container).with(container, deadline: 7.0, timeout: 0)
    expect(swarm_backend).to have_received(:delete_container).with(container, deadline: 7.0, force: true)
  end

  # @spec LLM-ROUTING-013
  it "uses the cleanup reserve after the candidate deadline expires" do
    now = 100.0
    executor = described_class.new(account: account, runner: runner, timeout: 60, deadline: 106.0,
      cleanup_deadline: 114.0, clock: ->(_) { now })
    executor.execute([ "codex", "exec", "hello" ])
    now = 106.0
    allow(backend).to receive(:stop_container) { now = 108.0 }

    executor.close

    expect(backend).to have_received(:stop_container).with(container, timeout: 0, deadline: 8.0)
    expect(backend).to have_received(:delete_container).with(container, force: true, deadline: 6.0)
  end

  # @spec LLM-ROUTING-013
  it "does not block close past the remaining candidate deadline" do
    now = 100.0
    executor = described_class.new(account: account, runner: runner, timeout: 60, deadline: 106.0,
      clock: ->(_) { now })
    executor.execute([ "codex", "exec", "hello" ])
    now = 105.9
    allow(backend).to receive(:stop_container) do
      now = 107.0
      raise Docker::Error::TimeoutError, "deadline reached"
    end

    expect { executor.close }.not_to raise_error

    expect(backend).to have_received(:stop_container).with(container,
      hash_including(timeout: 0, deadline: be_within(0.001).of(0.1)))
    expect(backend).not_to have_received(:delete_container)
  end

  # @spec LLM-ROUTING-003 LLM-ROUTING-005
  it "keeps API credentials out of the Docker exec environment" do
    captured_payload
    runner.update!(auth_type: "api_key", provider_api_key: create(:runner_api_key, user: user,
      api_service_type: "openai", api_key: "selected-secret"))
    allow(Containers::StandaloneTextCredential).to receive(:issue).and_return("scoped-identity")
    stub_text_exec { [ [], [], 0 ] }

    described_class.new(account: account, runner: runner, timeout: 30)
      .execute([ "codex", "exec", "hello" ], env: { "OPENAI_API_KEY" => "selected-secret" })

    expect(Containers::StandaloneTextCredential).to have_received(:issue).with(hash_including(
      account: account, runner: runner, env_keys: [ "OPENAI_API_KEY" ]
    ))
    expect(backend).to have_received(:exec_in_container_with_stdin).with(container, anything, hash_including(:Env)) do |_, _, options|
      expect(options.fetch(:Env)).not_to include(a_string_including("selected-secret"))
    end
  end

  # @spec LLM-ROUTING-005 LLM-ROUTING-006
  it "materializes request preparation and omits nil environment values" do
    payload = captured_payload
    preparation = AgentHarness::ExecutionPreparation.new(file_writes: [
      { path: "/tmp/request.json", content: "{}", mode: 0o640 }
    ])
    inputs = []
    stub_text_exec do |_c, _command, options = {}|
      inputs << options
      [ [], [], 0 ]
    end

    described_class.new(account: account, runner: runner, timeout: 30)
      .execute([ "codex", "exec", "hello" ], env: { "OPENAI_API_KEY" => nil }, preparation: preparation)

    header = input_header_of(payload.call)
    expect(header.fetch("preparation")).to eq([
      { "path" => "/tmp/request.json", "content" => "{}", "mode" => 416 }
    ])
    expect(text_options(inputs).fetch(:Env)).not_to include(a_string_including("PAID_TEXT_"))
    expect(text_options(inputs).fetch(:Env)).not_to include("OPENAI_API_KEY=")
  end

  # @spec LLM-ROUTING-005 LLM-ROUTING-006
  it "writes harness preparation paths beneath the container user's home" do
    Dir.mktmpdir("paid-text-home", "/tmp") do |home|
      config_path = "~/.config/opencode/opencode.json"
      input = {
        command: [ "python3", "-c", "from pathlib import Path; print(Path('#{config_path}').expanduser().read_text())" ],
        preparation: [ { path: config_path, content: "selected-model", mode: 0o600 } ],
        stdin_bytes: 0
      }.to_json + "\n"

      stdout, stderr, status = Open3.capture3(
        { "HOME" => home, "PAID_MAX_OUTPUT_BYTES" => "4096", "PAID_CREDENTIAL_IDENTITY" => nil },
        "python3", "-c", described_class::MATERIALIZE_COMMAND, stdin_data: input
      )

      expect(status).to be_success, stderr
      expect(stdout).to eq("selected-model\n")
      expect(File.read(File.join(home, ".config/opencode/opencode.json"))).to eq("selected-model")
    end
  end

  # @spec LLM-ROUTING-003 LLM-ROUTING-006
  it "forwards stdin data through the upgraded exec stream, not the environment" do
    payload = captured_payload
    inputs = []
    stub_text_exec do |_c, _command, options = {}|
      inputs << options
      [ [], [], 0 ]
    end

    described_class.new(account: account, runner: runner, timeout: 30)
      .execute([ "cursor", "-p" ], stdin_data: "private prompt")

    header, body = payload.call.split("\n", 2)
    diagnostic = JSON.parse(header)
    expect(diagnostic).to include("stdin_bytes" => "private prompt".bytesize,
      "argv_bytes" => [ "cursor", "-p" ].sum { |argument| argument.bytesize + 1 })
    expect(diagnostic).not_to have_key("environment_bytes")
    expect(diagnostic.to_json).not_to include("private prompt")
    expect(body).to eq("private prompt")
    expect(text_options(inputs).fetch(:stdin)).to be_a(StringIO)
    expect(text_options(inputs).fetch(:Env)).not_to include(a_string_including("PAID_TEXT_STDIN"))
    expect(text_options(inputs).fetch(:Env)).not_to include(a_string_including("private prompt"))
  end

  # @spec LLM-ROUTING-006
  it "keeps every exec environment entry within the execve per-string limit for large prompts" do
    payload = captured_payload
    prompt = "x" * 300_000
    inputs = []
    stub_text_exec do |_c, _command, options = {}|
      inputs << options
      [ [], [], 0 ]
    end

    described_class.new(account: account, runner: runner, timeout: 30)
      .execute([ "cursor", "-p" ], stdin_data: prompt)

    text_options(inputs).fetch(:Env).each do |entry|
      expect(entry.bytesize).to be <= 128 * 1024
    end
    header, body = payload.call.split("\n", 2)
    expect(JSON.parse(header).fetch("stdin_bytes")).to eq(prompt.bytesize)
    expect(body.bytesize).to eq(prompt.bytesize)
  end

  # @spec LLM-ROUTING-006
  it "rejects a single environment entry above the per-entry exec limit" do
    stub_text_exec { [ [], [], 0 ] }

    expect do
      described_class.new(account: account, runner: runner, timeout: 30)
        .execute([ "codex", "exec", "hello" ], env: { "PAID_BIG" => "y" * (described_class::MAX_ENV_ENTRY_BYTES + 1) })
    end.to raise_error(AgentHarness::ConfigurationError, /per-entry/)

    expect(backend).not_to have_received(:create_container)
  end

  # @spec LLM-ROUTING-005 LLM-ROUTING-006
  it "uses the outbound-capable runner network and resolves the proxy on it" do
    captured_payload
    allow(Containers::ProxyUrl).to receive(:resolve).and_return("http://web:3000")
    stub_text_exec { [ [], [], 0 ] }

    described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])

    expect(backend).to have_received(:create_container).with(hash_including(
      "HostConfig" => hash_including("NetworkMode" => NetworkPolicy::INFRA_NETWORK_NAME)
    ))
    expect(Containers::ProxyUrl).to have_received(:resolve).with(backend: backend, restricted: false)
  end

  # @spec LLM-ROUTING-005
  it "does not mount a repository or Rails workspace" do
    captured_payload
    stub_text_exec { [ [], [], 0 ] }

    described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])

    expect(backend).to have_received(:create_container).with(hash_including(
      "HostConfig" => hash_excluding("Binds")
    ))
  end

  # @spec LLM-ROUTING-006
  it "provides bounded CLI memory without additional swap or unbounded processes" do
    captured_payload
    stub_text_exec { [ [], [], 0 ] }

    described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])

    expect(backend).to have_received(:create_container).with(hash_including(
      "HostConfig" => hash_including(
        "Memory" => 1024 * 1024 * 1024,
        "MemorySwap" => 1024 * 1024 * 1024,
        "PidsLimit" => 100,
        "CpuQuota" => 100_000
      )
    ))
  end

  # @spec LLM-ROUTING-006
  context "with an admitted acceptance audit" do
    let(:request) { instance_double(IssueContinuationRequest, evidence: { "continuation_mode" => "acceptance_audit" }) }
    let(:run) do
      instance_double(AgentRun, analyze_issue_goal?: true, continuation_request: request,
        external_metadata: { "requested_resources" => { "memory_bytes" => 3.gigabytes } })
    end

    it "uses the host reservation for both memory limits" do
      captured_payload
      stub_text_exec { [ [], [], 0 ] }

      described_class.new(account:, runner:, timeout: 30, agent_run: run).execute([ "codex", "exec", "hello" ])

      expect(backend).to have_received(:create_container).with(hash_including(
        "HostConfig" => hash_including("Memory" => 3.gigabytes, "MemorySwap" => 3.gigabytes)
      ))
    end

    it "caps large reservations and falls back for missing or invalid reservations" do
      [ [ 4.gigabytes, 4.gigabytes ], [ 8.gigabytes, 4.gigabytes ], [ nil, 1.gigabyte ],
        [ -1, 1.gigabyte ], [ "4294967296", 1.gigabyte ] ].each do |reserved, expected|
        run.external_metadata["requested_resources"]["memory_bytes"] = reserved
        expect(described_class.memory_limit_for(run)).to eq(expected)
      end
    end

    it "keeps the default for other analysis runs" do
      allow(run).to receive(:continuation_request).and_return(nil)
      expect(described_class.memory_limit_for(run)).to eq(1.gigabyte)
    end
  end

  # @spec LLM-ROUTING-006
  it "bounds private CLI home storage separately from temporary storage" do
    captured_payload
    stub_text_exec { [ [], [], 0 ] }

    described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])

    expect(backend).to have_received(:create_container).with(hash_including(
      "HostConfig" => hash_including(
        "ReadonlyRootfs" => true,
        "Tmpfs" => {
          "/tmp" => "exec,size=#{64 * 1024 * 1024},mode=1777",
          "/home/agent" => "size=#{256 * 1024 * 1024},mode=0700,uid=1000,gid=1000"
        }
      )
    ))
  end

  # @spec LLM-ROUTING-006
  it "honors the caller timeout above two minutes" do
    captured_payload
    stub_text_exec { [ [], [], 0 ] }

    described_class.new(account: account, runner: runner, timeout: 300).execute([ "codex", "exec", "hello" ])

    expect(backend).to have_received(:exec_in_container_with_stdin).with(container, anything, hash_including(wait: 300))
  end

  # @spec LLM-ROUTING-006
  it "classifies Docker read timeouts as request timeouts" do
    captured_payload
    allow(backend).to receive(:exec_in_container_with_stdin).with(container, anything, hash_including(:Env))
      .and_raise(Docker::Error::TimeoutError, "read timeout")

    expect do
      described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])
    end.to raise_error(AgentHarness::TimeoutError, /timed out/)
  end

  # @spec LLM-ROUTING-006
  it "rejects an incomplete Docker exec instead of reporting success" do
    captured_payload
    allow(backend).to receive(:exec_in_container_with_stdin).with(container, anything, hash_including(:Env))
      .and_return([ [], [], nil ])

    expect do
      described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])
    end.to raise_error(AgentHarness::Error, /exit status unavailable/)
  end

  # @spec LLM-ROUTING-006
  it "classifies incomplete home preparation as a transport failure and removes the container" do
    allow(backend).to receive(:exec_in_container).with(container,
      [ "/bin/sh", "-ec", "chown agent:agent /home/agent && stat -c '%u:%g' /home/agent" ], hash_including(user: "root", Privileged: true))
      .and_return([ [], [], nil ])

    expect do
      described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])
    end.to raise_error(AgentHarness::ConfigurationError, /Trusted setup failed/)

    expect(backend).to have_received(:delete_container).with(container, force: true)
  end

  # @spec LLM-ROUTING-006
  it "classifies a Docker home preparation timeout as a request timeout" do
    allow(backend).to receive(:exec_in_container).with(container,
      [ "/bin/sh", "-ec", "chown agent:agent /home/agent && stat -c '%u:%g' /home/agent" ], hash_including(user: "root", Privileged: true))
      .and_raise(Docker::Error::TimeoutError, "read timeout")

    expect do
      described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])
    end.to raise_error(AgentHarness::TimeoutError, /timed out/)

    expect(backend).to have_received(:delete_container).with(container, force: true)
  end

  # @spec LLM-ROUTING-006
  it "fails closed when Docker cannot provision isolated execution" do
    allow(backend).to receive(:create_container).and_raise(Docker::Error::DockerError, "Docker unavailable")

    expect do
      described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])
    end.to raise_error(AgentHarness::ConfigurationError, /Unable to provision isolated text execution/)

    expect(backend).not_to have_received(:start_container)
  end

  # @spec LLM-ROUTING-006
  it "removes the container when the upgraded exec transport fails" do
    allow(backend).to receive(:exec_in_container_with_stdin).and_raise(Docker::Error::DockerError, "exec failed")

    expect do
      described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])
    end.to raise_error(AgentHarness::Error, /Isolated text execution failed/)

    expect(backend).to have_received(:delete_container).with(container, force: true)
  end

  # @spec LLM-ROUTING-005 LLM-ROUTING-006
  it "reuses one container across executor commands until closed" do
    captured_payload
    stub_text_exec { [ [], [], 0 ] }
    executor = described_class.new(account: account, runner: runner, timeout: 30)

    executor.execute([ "codex", "--version" ])
    executor.execute([ "codex", "exec", "hello" ])
    executor.close

    expect(backend).to have_received(:create_container).once
    expect(backend).to have_received(:delete_container).once
  end

  # @spec LLM-ROUTING-006
  it "labels the container with a fixed orphan-sweep lifetime from creation" do
    captured_payload
    freeze_time do
      stub_text_exec { [ [], [], 0 ] }

      described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "--version" ])

      expect(backend).to have_received(:create_container).with(hash_including(
        "Labels" => hash_including(
          "paid.expires_at" => described_class::STANDALONE_TEXT_MAX_LIFETIME.from_now.iso8601
        )
      ))
    end
  end

  # @spec LLM-ROUTING-006
  it "rejects a home-relative preparation path that escapes the allowed roots" do
    Dir.mktmpdir("paid-text-home", "/tmp") do |home|
      input = {
        command: [ "true" ],
        preparation: [ { path: "~/../../etc/paid-text-escape", content: "blocked", mode: 0o600 } ],
        stdin_bytes: 0
      }.to_json + "\n"

      _stdout, stderr, status = Open3.capture3(
        { "HOME" => home, "PAID_MAX_OUTPUT_BYTES" => "4096", "PAID_CREDENTIAL_IDENTITY" => nil },
        "python3", "-c", described_class::MATERIALIZE_COMMAND, stdin_data: input
      )

      expect(status).not_to be_success
      expect(stderr).to include("materialized file path is outside its allowed roots")
    end
  end

  # @spec LLM-ROUTING-006
  it "reads the command header from the exec stdin stream" do
    expect(described_class::MATERIALIZE_COMMAND).to include("sys.stdin.buffer.readline()")
    expect(described_class::MATERIALIZE_COMMAND).not_to include("PAID_TEXT_COMMAND")
    expect(described_class::MATERIALIZE_COMMAND).not_to include("PAID_TEXT_STDIN")
    expect(described_class::MATERIALIZE_COMMAND).not_to include("PAID_TEXT_PREPARATION")
  end

  # @spec LLM-ROUTING-006
  it "rejects input that ends before its declared byte count" do
    header = { command: [ "true" ], stdin_bytes: 5 }.to_json
    _stdout, stderr, status = Open3.capture3(
      { "PAID_MAX_OUTPUT_BYTES" => "100" }, "python3", "-c", described_class::MATERIALIZE_COMMAND,
      stdin_data: "#{header}\nabc"
    )

    expect(status).not_to be_success
    expect(stderr).to include("EOFError: isolated text input ended before the declared length")
  end

  # @spec LLM-ROUTING-006
  it "stops collection and raises a classified failure when output exceeds the cap" do
    captured_payload
    allow(Containers::StandaloneTextCredential).to receive(:issue).and_return("scoped-identity")
    stub_text_exec do |*, stream|
      next [ [], [], 0 ] unless stream

      stream.call(:stdout, "x" * (described_class::MAX_OUTPUT_BYTES + 1)) if stream
      [ [], [], 137 ]
    end

    expect do
      described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])
    end.to raise_error(AgentHarness::Error, /output limit/)

    expect(backend).to have_received(:stop_container).with(container, timeout: 0).at_least(:once)
  end

  # @spec SUBSCRIPTION-RUNNER-AUTH-002
  it "skips Codex harvest when no managed credential was captured" do
    stub_text_exec { [ [], [], 0 ] }
    executor = described_class.new(account: account, runner: runner, timeout: 30)
    executor.execute([ "codex", "exec", "hello" ])
    create(:runner_credential, account: account, runner: runner,
      token: file_fixture("codex_auth_valid.json").read)

    executor.close

    expect(backend).not_to have_received(:exec_in_container).with(container,
      [ "sh", "-lc", "base64 -w0 /home/agent/.codex/auth.json" ], hash_including(user: "agent"))
  end

  describe "rotating managed credentials" do
    let(:valid_codex_auth) { file_fixture("codex_auth_valid.json").read }
    let(:credential) do
      create(:runner_credential, account: account, created_by: user, runner: runner)
    end
    let(:lockfile) do
      Runners::ManagedCredentialLifecycle.managed_auth_lockfile_path(runner_key: "codex", credential: credential)
    end

    def rotated_codex_auth
      payload = JSON.parse(valid_codex_auth)
      payload["tokens"]["access_token"] = "eyJrotated-access-token"
      payload["tokens"]["refresh_token"] = "v1.rotated-refresh-token"
      JSON.generate(payload)
    end

    def stub_execs(rotation_stdout: nil, rotation_status: 0)
      stub_text_exec do |_c, command, _options = {}|
        next [ Array(rotation_stdout), [], rotation_status ] if command.include?("base64 -w0 /home/agent/.codex/auth.json")

        [ [], [], 0 ]
      end
    end

    def stub_blocked_rotation_persistence(started:, release:, completed:)
      allow(Runners::ManagedCredentialLifecycle).to receive(:persist_rotation!) do
        started << true
        release.pop
        completed << true
        Runners::ManagedCredentialLifecycle::Result.new(supported: true, performed: true, reason: "harvested")
      end
    end

    def stub_rotation_deadline
      allow(backend).to receive(:exec_in_container) do |_selected, command, options = {}|
        next [ [ agent_owner ], [], 0 ] if options[:user] == "root"
        next [ [ transport_state[:receipt] ], [], 0 ] if command == [ "sh", "-lc", "cat /home/agent/.paid-standalone-credential" ]
        next [ [], [], 0 ] unless command.include?("base64 -w0 /home/agent/.codex/auth.json")

        yield
        raise Docker::Error::TimeoutError, "deadline reached"
      end
    end

    def expect_credential_lease_released
      File.open(lockfile, File::WRONLY | File::CREAT, 0o600) do |file|
        expect { Timeout.timeout(0.5) { file.flock(File::LOCK_EX) } }.not_to raise_error
      end
    end

    around do |example|
      File.delete(lockfile) if File.exist?(lockfile)
      example.run
      File.delete(lockfile) if File.exist?(lockfile)
    end

    before do
      captured_payload
      credential.update!(token: valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "includes signed Codex provenance in the credential identity" do
      inputs = []
      stub_text_exec do |_selected, _command, options|
        inputs << options
        [ [], [], 0 ]
      end

      described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])
      identity = text_options(inputs).fetch(:Env).find { |entry| entry.start_with?("PAID_CREDENTIAL_IDENTITY=") }.split("=", 2).last

      expect(Containers::StandaloneTextCredential.verify(identity)).to include(
        credential_id: credential.id, credential_generation: credential.updated_at.iso8601(6))
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "harvests a rotation after refreshed Codex materialization" do
      refreshed = JSON.parse(valid_codex_auth)
      refreshed["tokens"]["refresh_token"] = "v1.endpoint-refreshed-token"
      stub_text_exec do |_selected, command, options|
        next [ [ Base64.strict_encode64(rotated_codex_auth) ], [], 0 ] if command.include?("base64 -w0 /home/agent/.codex/auth.json")

        if options[:Env]
          credential.update!(token: JSON.generate(refreshed), updated_at: credential.updated_at + 1.second)
          capture_materialization(options)
        end
        [ [], [], 0 ]
      end
      executor = described_class.new(account: account, runner: runner, timeout: 30)

      executor.execute([ "codex", "exec", "hello" ])
      executor.close

      expect(JSON.parse(credential.reload.token)).to eq(JSON.parse(rotated_codex_auth))
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "leases the captured Codex credential for harvest after a newer login is added" do
      stub_execs(rotation_stdout: Base64.strict_encode64(rotated_codex_auth))
      executor = described_class.new(account: account, runner: runner, timeout: 30)
      executor.execute([ "codex", "exec", "hello" ])
      newer = create(:runner_credential, account: account, runner: runner, token: valid_codex_auth)
      allow(Runners::ManagedCredentialLifecycle).to receive(:with_managed_auth_lease).and_call_original

      executor.close

      expect(Runners::ManagedCredentialLifecycle).to have_received(:with_managed_auth_lease)
        .with(runner_key: "codex", credential: credential, timeout: anything)
      expect(JSON.parse(credential.reload.token)).to eq(JSON.parse(rotated_codex_auth))
      expect(newer.reload.token).to eq(valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects a receipt left by a different Codex execution" do
      stub_execs(rotation_stdout: Base64.strict_encode64(rotated_codex_auth))
      executor = described_class.new(account: account, runner: runner, timeout: 30)
      executor.execute([ "codex", "exec", "hello" ])
      first_receipt = transport_state[:receipt]
      executor.execute([ "codex", "exec", "again" ])
      transport_state[:receipt] = first_receipt

      executor.close

      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "preserves a credential changed after Codex materialization" do
      stub_execs(rotation_stdout: Base64.strict_encode64(rotated_codex_auth))
      executor = described_class.new(account: account, runner: runner, timeout: 30)
      executor.execute([ "codex", "exec", "hello" ])
      credential.update!(updated_at: credential.updated_at + 1.second)

      executor.close

      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-002
    it "rejects an unsigned Codex materialization receipt" do
      stub_execs(rotation_stdout: Base64.strict_encode64(rotated_codex_auth))
      executor = described_class.new(account: account, runner: runner, timeout: 30)
      executor.execute([ "codex", "exec", "hello" ])
      transport_state[:receipt] = "unsigned"

      executor.close

      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    # @spec LLM-ROUTING-013
    it "executes Codex without waiting for another session credential lease" do
      stub_execs
      now = 100.0
      lease_timeouts = []
      executor = described_class.new(account: account, runner: runner, timeout: 60, deadline: 106.0,
        clock: ->(_) { now })
      allow(Runners::ManagedCredentialLifecycle).to receive(:acquire_lock_with_timeout) do |_file, timeout|
        lease_timeouts << timeout
        now += timeout
        false
      end

      expect { executor.execute([ "codex", "exec", "hello" ]) }.not_to raise_error

      expect(backend).to have_received(:exec_in_container_with_stdin)
      expect(lease_timeouts).to be_empty
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-009
    it "binds the materialization identity to the credential it will harvest" do
      stub_execs
      issued = nil
      allow(Containers::StandaloneTextCredential).to receive(:issue) do |**options|
        issued = options
        create(:runner_credential, account: account, created_by: user, runner: runner)
        "scoped-identity"
      end

      described_class.new(account: account, runner: runner, timeout: 30).execute([ "codex", "exec", "hello" ])

      expect(issued).to include(credential: credential)
    end

    # @spec LLM-ROUTING-013
    it "defers a blocked post-command credential harvest at the candidate deadline" do
      stub_execs
      now = 100.0
      executor = described_class.new(account: account, runner: runner, timeout: 60, deadline: 106.0,
        clock: ->(_) { now })
      executor.execute([ "codex", "exec", "hello" ])
      now = 105.9
      stub_rotation_deadline { now = 106.0 }

      expect { executor.close }.not_to raise_error

      expect(backend).to have_received(:exec_in_container).with(container,
        [ "sh", "-lc", "base64 -w0 /home/agent/.codex/auth.json" ],
        hash_including(user: "agent", deadline: be_within(0.001).of(0.1)))
      expect(backend).to have_received(:exec_in_container).with(container,
        [ "sh", "-lc", "cat /home/agent/.paid-standalone-credential" ],
        hash_including(user: "agent", deadline: be_within(0.001).of(0.1)))
      expect(backend).not_to have_received(:delete_container)
    end

    # @spec LLM-ROUTING-013
    it "returns at the candidate deadline while a captured rotation persists in recovery" do
      now = 100.0
      executor = described_class.new(account: account, runner: runner, timeout: 60, deadline: 106.0,
        clock: ->(_) { now })
      executor.execute([ "codex", "exec", "hello" ])
      now = 105.9
      started = Queue.new
      release = Queue.new
      completed = Queue.new
      stub_blocked_rotation_persistence(started:, release:, completed:)
      stub_text_exec do |_c, command, _options = {}|
        next [ [ Base64.strict_encode64(rotated_codex_auth) ], [], 0 ] if command.include?("base64 -w0 /home/agent/.codex/auth.json")

        [ [], [], 0 ]
      end

      expect { Timeout.timeout(0.5) { executor.close } }.not_to raise_error
      expect { Timeout.timeout(0.5) { started.pop } }.not_to raise_error

      release << true
      expect { Timeout.timeout(0.5) { completed.pop } }.not_to raise_error
      expect_credential_lease_released
    ensure
      release << true if release && release.empty?
    end

    # @spec LLM-ROUTING-013
    it "releases a transferred credential lease when recovery admission fails" do
      executor = described_class.new(account: account, runner: runner, timeout: 60,
        deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1)
      captured_lease = nil

      Dir.mktmpdir do |directory|
        recovery_lockfile = File.join(directory, "rotation.lock")
        allow(Runners::ManagedCredentialLifecycle).to receive(:managed_auth_lockfile_path).and_return(recovery_lockfile)
        allow(Thread).to receive(:new).and_raise(ThreadError)

        expect do
          Runners::ManagedCredentialLifecycle.with_managed_auth_lease(runner_key: "codex", credential: nil, timeout: 0.1) do |lease|
            captured_lease = lease
            executor.send(:persist_captured_rotation, nil, "synthetic-captured-rotation", lease)
          end
        end.to raise_error(ThreadError)

        File.open(recovery_lockfile, File::WRONLY | File::CREAT, 0o600) do |file|
          expect(file.flock(File::LOCK_EX | File::LOCK_NB)).to eq(0)
        end
      end
    ensure
      captured_lease&.release! unless captured_lease&.instance_variable_get(:@file)&.closed?
    end

    # @spec LLM-ROUTING-005 SUBSCRIPTION-RUNNER-AUTH-005
    it "harvests a rotated auth file once when the container closes" do
      stub_execs(rotation_stdout: Base64.strict_encode64(rotated_codex_auth))
      executor = described_class.new(account: account, runner: runner, timeout: 30)

      executor.execute([ "codex", "--version" ])
      executor.execute([ "codex", "exec", "hello" ])
      expect(JSON.parse(credential.reload.token)).to eq(JSON.parse(valid_codex_auth))
      executor.close

      parsed = JSON.parse(credential.reload.token)
      expect(parsed["tokens"]["access_token"]).to eq("eyJrotated-access-token")
      expect(File).to exist(lockfile)
      expect(backend).to have_received(:exec_in_container).with(container,
        [ "sh", "-lc", "base64 -w0 /home/agent/.codex/auth.json" ], hash_including(user: "agent")).once
    end

    # @spec LLM-ROUTING-005 SUBSCRIPTION-RUNNER-AUTH-005
    it "keeps the run successful when the harvest finds no rotation" do
      stub_execs(rotation_stdout: nil)

      executor = described_class.new(account: account, runner: runner, timeout: 30)
      result = executor.execute([ "codex", "exec", "hello" ])
      executor.close

      expect(result.exit_code).to eq(0)
      expect(credential.reload.token).to eq(valid_codex_auth)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-005
    it "keeps a successful request successful when its post-command harvest lease is busy" do
      stub_execs(rotation_stdout: Base64.strict_encode64(rotated_codex_auth))
      executor = described_class.new(account: account, runner: runner, timeout: 30)
      executor.execute([ "codex", "exec", "hello" ])
      allow(Runners::ManagedCredentialLifecycle).to receive(:with_managed_auth_lease)
        .and_raise(Runners::ManagedCredentialLifecycle::CredentialBusyError)

      expect { executor.close }.not_to raise_error

      expect(backend).to have_received(:delete_container).with(container, force: true)
    end

    # @spec LLM-ROUTING-005 SUBSCRIPTION-RUNNER-AUTH-005
    it "does not harvest when the runner authenticates with an API key" do
      runner.update!(auth_type: "api_key", provider_api_key: create(:runner_api_key, user: user,
        api_service_type: "openai", api_key: "selected-secret"))
      calls = []
      stub_text_exec do |_c, command, _options = {}|
        calls << command
        [ [], [], 0 ]
      end

      executor = described_class.new(account: account, runner: runner, timeout: 30)
      executor.execute([ "codex", "exec", "hello" ])
      executor.close

      expect(calls.count { |command| command.include?(described_class::MATERIALIZE_COMMAND) }).to eq(1)
    end

    # @spec LLM-ROUTING-005 SUBSCRIPTION-RUNNER-AUTH-005
    it "harvests managed Claude native credentials once during execution" do
      claude_user = create(:user, :with_default_runner, account: account)
      claude_runner = claude_user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
      credential.update!(runner_key: "claude", expires_at: 8.hours.from_now,
        token: JSON.generate("claudeAiOauth" => { "accessToken" => "access", "refreshToken" => "refresh",
          "expiresAt" => 8.hours.from_now.iso8601 }))
      allow(Runners::ManagedCredentialLifecycle).to receive(:managed_auth_redis)
        .and_return(instance_double(Redis, set: true, eval: 1))
      calls = []
      stub_text_exec do |_c, command, _options = {}|
        calls << command
        [ [], [], 0 ]
      end

      executor = described_class.new(account: account, runner: claude_runner, timeout: 30)
      executor.execute([ "claude", "--version" ])
      executor.close

      expect(calls.count { |command| command.include?(described_class::MATERIALIZE_COMMAND) }).to eq(1)
      expect(calls.count(Runners::ManagedCredentialLifecycle.rotation_read_command("claude"))).to eq(1)
    end
  end
end
