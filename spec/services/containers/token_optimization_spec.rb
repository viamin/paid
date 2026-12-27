# frozen_string_literal: true

require "rails_helper"
require "open3"
require "shellwords"
require "timeout"

RSpec.describe Containers::TokenOptimization do
  let(:container_service) { instance_double(Containers::Provision) }
  let(:exec_success) { Containers::Provision::Result.success(stdout: "ok", stderr: "", exit_code: 0) }

  before do
    allow(container_service).to receive(:execute).and_return(exec_success)
    allow(Rails.logger).to receive(:info)
    allow(Rails.logger).to receive(:warn)
  end

  describe ".rtk_init_for_runner" do
    context "with supported runners" do
      {
        "claude" => %w[],
        "claude_code" => %w[],
        "copilot" => %w[],
        "codex" => %w[--codex],
        "gemini" => %w[--gemini],
        "cursor" => %w[--agent cursor]
      }.each do |runner, extra_flags|
        it "runs rtk init with correct flags for #{runner}" do
          base = described_class::RTK_HOOKLESS_RUNNERS.include?(runner) ? [] : %w[--auto-patch --hook-only]
          expected_command = [ "timeout", "--kill-after=1s", "20s", "rtk", "init", "-g", *base, *extra_flags ]

          expect(container_service).to receive(:execute)
            .with(expected_command, timeout: described_class::RTK_INIT_TIMEOUT)

          described_class.rtk_init_for_runner(container_service: container_service, runner_key: runner)
        end
      end

      it "accepts symbol runner keys" do
        expect(container_service).to receive(:execute)
          .with([ "timeout", "--kill-after=1s", "20s", "rtk", "init", "-g", "--codex" ], timeout: described_class::RTK_INIT_TIMEOUT)

        described_class.rtk_init_for_runner(container_service: container_service, runner_key: :codex)
      end

      it "uses a bare init for hookless runners (no --hook-only/--auto-patch)" do
        expect(container_service).to receive(:execute)
          .with([ "timeout", "--kill-after=1s", "20s", "rtk", "init", "-g", "--codex" ], timeout: described_class::RTK_INIT_TIMEOUT)

        described_class.rtk_init_for_runner(container_service: container_service, runner_key: "codex")
      end
    end

    # @spec AGENT-HARNESS-008
    context "with unsupported runners" do
      %w[opencode kilocode pi unknown_runner].each do |runner|
        it "does not call execute for #{runner}" do
          expect(container_service).not_to receive(:execute)

          described_class.rtk_init_for_runner(container_service: container_service, runner_key: runner)
        end
      end
    end

    it "is non-fatal when execute raises" do
      allow(container_service).to receive(:execute)
        .and_raise(Containers::Provision::ExecutionError.new("boom"))

      expect {
        described_class.rtk_init_for_runner(container_service: container_service, runner_key: "claude")
      }.not_to raise_error

      expect(Rails.logger).to have_received(:warn).with(
        hash_including(message: "container_manager.rtk_init_failed", runner: "claude")
      )
    end
  end

  describe ".codegraph_setup" do
    it "calls codegraph_init and codegraph_install" do
      expect(described_class).to receive(:codegraph_init).with(container_service: container_service)
      expect(described_class).to receive(:codegraph_install).with(container_service: container_service)

      described_class.codegraph_setup(container_service: container_service)
    end

    it "executes both commands through the container service" do
      described_class.codegraph_setup(container_service: container_service)

      expect(container_service).to have_received(:execute).with(
        [ "timeout", "--kill-after=1s", "110s", "codegraph", "init" ], timeout: described_class::CODEGRAPH_INIT_TIMEOUT
      )
      expect(container_service).to have_received(:execute).with(
        [ "timeout", "--kill-after=1s", "20s", "codegraph", "install", "--yes", "--location=global", "--no-permissions" ],
        env: { "CLAUDE_CONFIG_DIR" => "/home/agent/.claude" },
        timeout: described_class::CODEGRAPH_INSTALL_TIMEOUT
      )
    end
  end

  describe ".codegraph_init" do
    it "runs codegraph init in the workspace" do
      expect(container_service).to receive(:execute)
        .with([ "timeout", "--kill-after=1s", "110s", "codegraph", "init" ], timeout: described_class::CODEGRAPH_INIT_TIMEOUT)

      described_class.codegraph_init(container_service: container_service)
    end

    it "is non-fatal when execute raises" do
      allow(container_service).to receive(:execute)
        .and_raise(Containers::Provision::TimeoutError.new("timed out"))

      expect {
        described_class.codegraph_init(container_service: container_service)
      }.not_to raise_error

      expect(Rails.logger).to have_received(:warn).with(
        hash_including(message: "container_manager.codegraph_init_failed")
      )
    end
  end

  describe ".codegraph_install" do
    it "configures MCP globally without modifying project files" do
      expect(container_service).to receive(:execute)
        .with([ "timeout", "--kill-after=1s", "20s", "codegraph", "install", "--yes", "--location=global", "--no-permissions" ],
              env: { "CLAUDE_CONFIG_DIR" => "/home/agent/.claude" },
              timeout: described_class::CODEGRAPH_INSTALL_TIMEOUT)

      described_class.codegraph_install(container_service: container_service)
    end

    it "is non-fatal when execute raises" do
      allow(container_service).to receive(:execute)
        .and_raise(StandardError, "install failed")

      expect {
        described_class.codegraph_install(container_service: container_service)
      }.not_to raise_error

      expect(Rails.logger).to have_received(:warn).with(
        hash_including(message: "container_manager.codegraph_install_failed")
      )
    end
  end

  # @spec AGENT-HARNESS-008
  describe "optional command deadlines" do
    def with_blocked_optional_command(ignore_term: false, teardown_delay: 0)
      backend = instance_double(Containers::Backends::Base)
      container = instance_double(Docker::Container, id: "optional-tool-fixture")
      service = Containers::Provision.new(project: instance_double(Project), backend: backend)
      service.instance_variable_set(:@container, container)
      child_pid = nil

      Dir.mktmpdir("optional-tool-deadline") do |directory|
        %w[codegraph rtk].each do |tool|
          path = File.join(directory, tool)
          program = ignore_term ? 'trap("TERM") {}; loop { sleep 20 }' : "sleep 20"
          File.write(path, "#!/bin/sh\nexec #{Shellwords.escape(RbConfig.ruby)} -e #{Shellwords.escape(program)}\n")
          File.chmod(0o755, path)
        end
        allow(service).to receive_messages(
          options: { timeout_seconds: 3 },
          environment_variables: [ "PATH=#{directory}:#{ENV.fetch('PATH')}" ],
          watchdog_poll_interval: 0.01,
          oom_exit_diagnostics: {}
        )
        allow(service).to receive(:log_system)
        allow(backend).to receive(:exec_in_container) do |_container, command, **options|
          environment = options.fetch(:Env).to_h { |entry| entry.split("=", 2) }
          Open3.popen3(environment, *command, pgroup: true) do |stdin, stdout, stderr, waiter|
            child_pid = waiter.pid
            stdin.close
            begin
              Timeout.timeout(20) do
                output = [ stdout.read, stderr.read, waiter.value.exitstatus || 137 ]
                sleep(teardown_delay) # a loaded host returning the killed exec late
                output
              end
            ensure
              if waiter.alive?
                begin
                  Process.kill("KILL", -child_pid)
                rescue Errno::ESRCH
                  nil
                end
                raise "Optional setup fixture did not stop" unless waiter.join(2)
              end
              child_pid = nil
            end
          end
        end
        allow(backend).to receive(:stop_container) do
          Process.kill("TERM", -child_pid) if child_pid
        end
        yield service, backend
      end
    ensure
      Process.kill("KILL", -child_pid) if child_pid
    end

    before do
      stub_const("Containers::TokenOptimization::CODEGRAPH_INIT_TIMEOUT", 3)
      stub_const("Containers::TokenOptimization::CODEGRAPH_INSTALL_TIMEOUT", 3)
      stub_const("Containers::TokenOptimization::RTK_INIT_TIMEOUT", 3)
      stub_const("Containers::TokenOptimization::WATCHDOG_MARGIN", 2)
    end

    %i[codegraph_init codegraph_install rtk_init_for_runner].each do |operation|
      it "preserves the agent container when #{operation} exceeds its process deadline" do
        with_blocked_optional_command do |service, backend|
          arguments = { container_service: service }
          arguments[:runner_key] = "claude" if operation == :rtk_init_for_runner
          described_class.public_send(operation, **arguments)

          expect(backend).not_to have_received(:stop_container)
          expect(Rails.logger).to have_received(:warn).with(hash_including(error: a_string_matching(/timed out|124/)))
        end
      end
    end

    it "preserves the container when a killed setup exec returns late on a loaded host" do
      stub_const("Containers::TokenOptimization::CODEGRAPH_INIT_TIMEOUT", 13)
      stub_const("Containers::TokenOptimization::WATCHDOG_MARGIN", 10)

      with_blocked_optional_command(teardown_delay: 3) do |service, backend|
        allow(service).to receive(:options).and_return(timeout_seconds: 13)
        described_class.codegraph_init(container_service: service)

        expect(backend).not_to have_received(:stop_container)
      end
    end

    it "kills a setup process that ignores TERM without stopping the container" do
      # Long enough for the fixture to install its TERM trap on a loaded host.
      stub_const("Containers::TokenOptimization::CODEGRAPH_INIT_TIMEOUT", 8)
      stub_const("Containers::TokenOptimization::WATCHDOG_MARGIN", 4)

      with_blocked_optional_command(ignore_term: true) do |service, backend|
        allow(service).to receive(:options).and_return(timeout_seconds: 8)
        described_class.codegraph_init(container_service: service)

        expect(backend).not_to have_received(:stop_container)
        expect(Rails.logger).to have_received(:warn).with(hash_including(error: a_string_matching(/137/)))
      end
    end

    it "reports unsuccessful setup as a warning rather than successful initialization" do
      allow(container_service).to receive(:execute).and_return(
        Containers::Provision::Result.failure(error: "setup rejected", exit_code: 2)
      )

      described_class.codegraph_init(container_service: container_service)

      expect(Rails.logger).to have_received(:warn).with(hash_including(error: "setup rejected"))
      expect(Rails.logger).not_to have_received(:info).with(hash_including(message: "container_manager.codegraph_initialized"))
    end
  end
end
