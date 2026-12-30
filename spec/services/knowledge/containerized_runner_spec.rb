# frozen_string_literal: true

require "rails_helper"

RSpec.describe Knowledge::ContainerizedRunner, :no_db do
  let(:project) { Struct.new(:id, :full_name, :github_credential).new(42, "owner/repo") }
  let(:commit_sha) { "a" * 40 }

  let(:mock_volume) do
    instance_double(Docker::Volume, remove: true)
  end

  let(:mock_container) do
    instance_double(
      Docker::Container,
      id: "collector123",
      info: { "Config" => { "Env" => [] } },
      json: {},
      start: true,
      stop: true,
      delete: true,
      exec: [ [ "output" ], [ "" ], 0 ]
    )
  end

  let(:mock_bridge_network) do
    instance_double(Docker::Network, connect: true, disconnect: true)
  end

  # The runner binds each container to a persisted CollectorRun lease. These
  # :no_db unit specs drive a project-shaped struct, so the lifecycle owner is
  # injected at its ActiveRecord boundary rather than persisted.
  let(:collector_run) do
    instance_double(
      CollectorRun,
      id: 7,
      acquire_container_lease!: "lease-token-abc",
      renew_container_lease!: true,
      release_container_lease!: true,
      mark_failed_unless_started!: nil
    )
  end

  let(:git_status) { instance_double(Process::Status, success?: true, exitstatus: 0) }
  # The wait thread's `pid` is a singleton method open3 attaches (not a real
  # Thread instance method), so a plain double stands in for it.
  let(:git_wait_thr) { double(pid: 42_001, value: git_status) }

  # The runner binds the container lease to a real collector's run and picks
  # that collector from the process-global registry. Publish a deterministic
  # registry for these examples and restore the suite's registry afterwards,
  # so the lease assertions never depend on what another spec file left
  # behind.
  around do |example|
    original_registry = Knowledge::CollectorRunner.registry.dup
    example.run
  ensure
    Knowledge::CollectorRunner.replace_registry!(original_registry)
  end

  before do
    Knowledge::CollectorRunner.reset_registry!
    Knowledge::CollectorRunner.register("routes", Knowledge::Collectors::RoutesCollector)

    allow(ProjectVersion).to receive(:create_or_find_by!).and_return(instance_double(ProjectVersion))
    allow(CollectorRun).to receive(:create_or_find_by!).and_return(collector_run)
    allow(mock_container).to receive(:connection).and_return(Docker.connection)
    allow(mock_container).to receive(:connection=)
    allow(Docker::Container).to receive(:create).and_return(mock_container)
    allow(Docker::Container).to receive(:get).with("collector123", {}, anything).and_return(mock_container)
    allow(Docker::Volume).to receive_messages(create: mock_volume, get: mock_volume)
    allow(Docker::Network).to receive(:get).with("bridge").and_return(mock_bridge_network)
    # Stub host-side git clone
    allow(Dir).to receive(:mktmpdir).and_return("/tmp/paid-collector-test")
    allow(Open3).to receive(:popen3)
      .and_yield(StringIO.new, StringIO.new, StringIO.new, git_wait_thr)
    allow(FileUtils).to receive(:chmod)
    allow(FileUtils).to receive(:rm_rf)
    # Stub tar streaming and Docker archive_in_stream for seeding
    tar_stdout = instance_double(IO, read: nil, binmode: nil)
    tar_stderr = instance_double(IO, read: "")
    tar_status = instance_double(Process::Status, success?: true, exitstatus: 0)
    tar_wait_thr = instance_double(Thread, value: tar_status)
    allow(Open3).to receive(:popen3)
      .with("tar", "-cf", "-", "-C", "/tmp/paid-collector-test", ".")
      .and_yield(instance_double(IO), tar_stdout, tar_stderr, tar_wait_thr)
    allow(mock_container).to receive(:archive_in_stream)
  end

  describe ".available?" do
    it "returns true when Docker is reachable" do
      allow(Docker).to receive(:ping).and_return("OK")
      expect(described_class.available?).to be true
    end

    it "returns false when Docker is unreachable" do
      allow(Docker).to receive(:ping).and_raise(Excon::Error::Socket.new(StandardError.new("connect failed")))
      expect(described_class.available?).to be false
    end

    it "returns false when COLLECTORS_USE_HOST is set" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("COLLECTORS_USE_HOST").and_return("true")
      expect(described_class.available?).to be false
    end
  end

  describe "CONTAINER_DEFAULTS" do
    it "uses 4GB memory limit" do
      expect(described_class::CONTAINER_DEFAULTS[:memory_bytes]).to eq(4 * 1024 * 1024 * 1024)
    end

    it "uses 1 CPU" do
      expect(described_class::CONTAINER_DEFAULTS[:cpu_quota]).to eq(100_000)
    end

    it "uses 5-minute timeout" do
      expect(described_class::CONTAINER_DEFAULTS[:timeout_seconds]).to eq(300)
    end

    it "uses paid-agent:latest image" do
      expect(described_class::CONTAINER_DEFAULTS[:image]).to eq("paid-agent:latest")
    end
  end

  describe "DATABASE_YML_STUB" do
    it "is valid YAML" do
      expect { YAML.safe_load(described_class::DATABASE_YML_STUB) }.not_to raise_error
    end

    it "provides sqlite3 in-memory config for all standard environments" do
      config = YAML.safe_load(described_class::DATABASE_YML_STUB)
      expect(config.keys).to contain_exactly("test", "development", "production")
      config.each_value do |env_config|
        expect(env_config).to eq({ "adapter" => "sqlite3", "database" => ":memory:" })
      end
    end
  end

  describe "#run" do
    let(:runner_result) do
      {
        project_version: Object.new,
        results: [ { collector_type: "test", status: "completed", artifacts_count: 1 } ]
      }
    end

    before do
      allow(Knowledge::CollectorRunner).to receive(:call).and_return(runner_result)
    end

    # @spec KNOWLEDGE-020
    it "authenticates only the fetch and keeps the origin URL free of credentials" do
      project.github_credential = "test-credential"
      header = "Authorization: Basic #{Base64.strict_encode64("x-access-token:test-credential")}"
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(Open3).to have_received(:popen3).with(
        "git", "-C", "/tmp/paid-collector-test", "remote", "add", "origin", "https://github.com/owner/repo.git", pgroup: true
      )
      expect(Open3).to have_received(:popen3).with(
        hash_including("GIT_CONFIG_KEY_0" => "http.https://github.com/owner/repo.git.extraHeader", "GIT_CONFIG_VALUE_0" => header),
        "git", "-C", "/tmp/paid-collector-test", "fetch", "--depth", "1", "origin", commit_sha, pgroup: true
      )
    end

    # @spec KNOWLEDGE-020
    it "redacts the original credential without looking it up again on failure" do
      token = "test-credential"
      encoded = Base64.strict_encode64("x-access-token:#{token}")
      expect(project).to receive(:github_credential).once.and_return(token)
      runner = described_class.new(project: project, commit_sha: commit_sha)
      status = instance_double(Process::Status, success?: false, exitstatus: 128)
      allow(runner).to receive(:capture_host_git).and_call_original
      allow(runner).to receive(:capture_host_git).with(array_including("fetch"), timeout: anything, env: anything)
        .and_return([ "", "Denied #{token} #{encoded}", status ])

      expect { runner.run }.to raise_error(described_class::CloneError) do |error|
        expect(error.message).to include("Denied [REDACTED] [REDACTED]")
      end
    end

    it "clones on host before provisioning the container" do
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(Open3).to have_received(:popen3)
        .with("git", "init", "/tmp/paid-collector-test", pgroup: true)
      expect(Open3).to have_received(:popen3).with(
        "git", "-C", "/tmp/paid-collector-test",
        "fetch", "--depth", "1", "origin", commit_sha, pgroup: true
      )
    end

    # @spec KNOWLEDGE-016
    it "allows the pinned shallow fetch five minutes before timing out" do
      allow(Timeout).to receive(:timeout).and_yield

      described_class.new(project: project, commit_sha: commit_sha).run

      expect(Timeout).to have_received(:timeout).with(300)
    end

    # @spec KNOWLEDGE-016
    it "fails a timed-out pinned fetch as a CloneError naming the invocation and budget" do
      stub_fetch_timeout
      runner = described_class.new(project: project, commit_sha: commit_sha)
      allow(runner).to receive(:sleep)

      expect { runner.run }.to raise_error(Knowledge::ContainerizedRunner::CloneTimeoutError) do |error|
        expect(error).to be_a(Knowledge::ContainerizedRunner::CloneError)
        expect(error.message).to eq(
          "git -C /tmp/paid-collector-test fetch --depth 1 origin #{commit_sha} timed out after 300 seconds"
        )
      end

      expect(FileUtils).to have_received(:rm_rf).with("/tmp/paid-collector-test")
    end

    # @spec KNOWLEDGE-016
    it "terminates the timed-out fetch process instead of stranding it in the removed checkout" do
      stub_fetch_timeout
      runner = described_class.new(project: project, commit_sha: commit_sha)
      allow(runner).to receive(:sleep)

      expect { runner.run }.to raise_error(Knowledge::ContainerizedRunner::CloneTimeoutError)

      expect(Process).to have_received(:kill).with("TERM", -42_001)
      expect(Process).to have_received(:kill).with("KILL", -42_001)
    end

    # @spec KNOWLEDGE-018
    it "reports a failed host Git command with its invocation, exit status, and available output" do
      failed_wait_thr = double(
        pid: 42_001,
        value: instance_double(Process::Status, success?: false, exitstatus: 128)
      )
      allow(Open3).to receive(:popen3)
        .with("git", "-C", "/tmp/paid-collector-test", "fetch", "--depth", "1", "origin", commit_sha, pgroup: true)
        .and_yield(StringIO.new, StringIO.new, StringIO.new, failed_wait_thr)

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::CloneError,
        "git -C /tmp/paid-collector-test fetch --depth 1 origin #{commit_sha} failed (exit 128): no output"
      )
      expect(FileUtils).to have_received(:rm_rf).with("/tmp/paid-collector-test")
    end

    # @spec KNOWLEDGE-016
    it "wraps a raw staging timeout as a clone failure and removes the checkout" do
      allow(FileUtils).to receive(:chmod).and_raise(Timeout::Error, "execution expired")

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(Knowledge::ContainerizedRunner::CloneError, "Failed to clone repo: execution expired")

      expect(FileUtils).to have_received(:rm_rf).with("/tmp/paid-collector-test")
    end

    # @spec KNOWLEDGE-016
    it "classifies an unexpected staging failure as retryable" do
      allow(FileUtils).to receive(:chmod).and_raise(RuntimeError, "operation not supported")

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(Knowledge::ContainerizedRunner::CloneError, /Failed to clone repo/)

      expect(FileUtils).to have_received(:rm_rf).with("/tmp/paid-collector-test")
    end

    it "creates a named volume instead of bind-mounting host paths" do
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(Docker::Volume).to have_received(:create).with(
        a_string_matching(/\Apaid-collector-42-[a-f0-9]{8}\z/),
        hash_including(
          "Labels" => hash_including(
            "paid.managed" => "true",
            "paid.resource" => "collector_volume",
            "paid.project_id" => "42"
          )
        )
      )
    end

    it "provisions a container with the named volume and runs collectors" do
      result = described_class.new(project: project, commit_sha: commit_sha).run

      expect(Docker::Container).to have_received(:create).with(
        hash_including(
          "Image" => "paid-agent:latest",
          "HostConfig" => hash_including(
            "NetworkMode" => "bridge",
            "Memory" => 4 * 1024 * 1024 * 1024,
            "Binds" => [ a_string_matching(%r{\Apaid-collector-42-[a-f0-9]{8}:/workspace:rw\z}) ]
          )
        )
      )
      expect(mock_container).to have_received(:start)
      expect(result[:results].first[:status]).to eq("completed")
    end

    # @spec KNOWLEDGE-017
    it "classifies Docker provisioning timeouts as provisioning failures" do
      allow(Docker::Container).to receive(:create)
        .and_raise(Docker::Error::ServerError.new("read timeout reached"))

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        "Failed to provision collector container: read timeout reached"
      )
    end

    # @spec KNOWLEDGE-017
    it "classifies Docker transport faults during provisioning as provisioning failures" do
      allow(Docker::Container).to receive(:create)
        .and_raise(Excon::Error::Socket.new(StandardError.new("connection reset")))

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        /Failed to provision collector container: connection reset/
      )
    end

    # @spec KNOWLEDGE-017
    it "preserves a partial-provision transport fault when Docker cleanup also fails" do
      socket_error = Excon::Error::Socket.new(StandardError.new("connection reset"))
      allow(mock_container).to receive(:start).and_raise(socket_error)
      allow(mock_container).to receive(:stop).and_raise(socket_error)
      allow(mock_container).to receive(:delete).and_raise(socket_error)
      allow(Docker::Volume).to receive(:get).and_raise(socket_error)

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        /Failed to provision collector container: connection reset/
      )

      expect(FileUtils).to have_received(:rm_rf).with("/tmp/paid-collector-test")
      expect(collector_run).not_to have_received(:release_container_lease!)
    end

    # @spec KNOWLEDGE-019
    # Regression: a bounded KNOWLEDGE-017 retry (previous lease retained after a
    # failed cleanup) or a GoodJob re-perform after worker loss both re-enter
    # #run while the prior lease has not yet expired. That raised the model's
    # bare ContainerLeaseUnavailable, which collector jobs do not retry_on,
    # discarding the bounded retry chain instead of waiting out the transient
    # condition like other provisioning faults.
    it "classifies an unavailable container lease as a retryable provisioning failure" do
      allow(collector_run).to receive(:acquire_container_lease!)
        .and_raise(CollectorRun::ContainerLeaseUnavailable, "collector container lease is still active")

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        "Failed to acquire collector container lease: collector container lease is still active"
      )
    end

    # @spec KNOWLEDGE-019
    # Regression: the lease owner's run is created before container setup. A
    # setup failure left it "pending", which the staleness detector treats as
    # in flight, so the commit was never re-collected.
    it "fails the lease owner's unstarted run when container provisioning fails" do
      allow(Docker::Container).to receive(:create)
        .and_raise(Docker::Error::ServerError.new("read timeout reached"))

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(Knowledge::ContainerizedRunner::ProvisionError)

      expect(collector_run).to have_received(:mark_failed_unless_started!)
        .with(error: "Failed to provision collector container: read timeout reached")
    end

    # @spec KNOWLEDGE-019
    it "binds the lease to the first requested collector's run" do
      described_class.new(project: project, commit_sha: commit_sha,
        options: { collector_types: %w[git_history routes] }).run

      expect(CollectorRun).to have_received(:create_or_find_by!)
        .with(project_version: anything, collector_type: "git_history")
    end

    # @spec KNOWLEDGE-019
    # Regression: a synthetic lifecycle row for full collections was never
    # transitioned by CollectorRunner and stayed "pending" forever.
    it "binds the lease to the first registered collector's run for a full collection" do
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(CollectorRun).to have_received(:create_or_find_by!)
        .with(project_version: anything, collector_type: Knowledge::CollectorRunner.registry.keys.first)
    end

    # @spec KNOWLEDGE-019
    # Regression: the lease was only renewed from #execute (collector commands),
    # so a slow/large repository could still be mid-setup when the 10-minute
    # lease expired, letting the janitor treat the live container as abandoned.
    it "renews the lease before each workspace setup command" do
      described_class.new(project: project, commit_sha: commit_sha).run

      # chown(workspace), mkdir, database.yml stub, chmod(workspace), chmod(writable), chown(writable)
      expect(collector_run).to have_received(:renew_container_lease!).with(token: "lease-token-abc").exactly(6).times
    end

    # @spec KNOWLEDGE-019
    # Regression: unbounded tar streaming into the container had no renewal at
    # all, so a large repository transfer alone could exceed the lease window.
    it "renews the lease mid-stream when tar transfer outlives the renewal interval" do
      allow(mock_container).to receive(:archive_in_stream) do |_path, &block|
        block.call
        travel(described_class::LEASE_RENEWAL_INTERVAL + 1.second)
        block.call
      end

      described_class.new(project: project, commit_sha: commit_sha).run

      expect(collector_run).to have_received(:renew_container_lease!).with(token: "lease-token-abc").at_least(:once)
    end

    # @spec KNOWLEDGE-019
    it "does not renew the lease on every tar chunk before the renewal interval elapses" do
      renewal_calls = 0
      allow(collector_run).to receive(:renew_container_lease!) { renewal_calls += 1 }
      allow(mock_container).to receive(:archive_in_stream) do |_path, &block|
        3.times { block.call }
      end

      described_class.new(project: project, commit_sha: commit_sha).run

      expect(renewal_calls).to eq(6) # only the per-setup-command renewals; no mid-stream renewal fired
    end

    it "streams repo tar into the container via Docker API" do
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(Open3).to have_received(:popen3).with(
        "tar", "-cf", "-", "-C", "/tmp/paid-collector-test", "."
      )
      expect(mock_container).to have_received(:archive_in_stream).with("/workspace")
    end

    # @spec KNOWLEDGE-018
    it "enforces root ownership and read-only permissions after seeding" do
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(Docker::Container).to have_received(:create).with(hash_including(
        "User" => "agent",
        "HostConfig" => hash_including(
          "ReadonlyRootfs" => true, "CapDrop" => [ "ALL" ], "SecurityOpt" => [ "no-new-privileges:true" ]
        )
      ))

      # chown to root so the agent user cannot restore write permissions
      expect(mock_container).to have_received(:exec).with(
        [ "/usr/bin/chown", "-R", "root:root", "/workspace" ],
        hash_including(user: "root", Privileged: true)
      )
      expect(mock_container).to have_received(:exec).with(
        [ "/usr/bin/chmod", "-R", "a=rX", "/workspace" ],
        hash_including(user: "root", Privileged: true)
      )
    end

    # Regression: without writable log/ and tmp/, `bin/rails routes` fails
    # during logger initialization with "Unable to access log file. Please
    # ensure that /workspace/log/development.log exists and is writable".
    # This surfaced after #1167 raised the memory limit past the point where
    # Rails could finish booting and hit the logger.
    it "pre-creates log/ and tmp/ before locking the workspace read-only" do
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(mock_container).to have_received(:exec).with(
        [ "/usr/bin/mkdir", "-p", "/workspace/log", "/workspace/tmp" ],
        hash_including(user: "root", Privileged: true)
      )
    end

    # Prepare Rails writable paths before sealing the source tree.
    it "creates Rails writable dirs before applying the read-only chmod" do
      call_order = []
      allow(mock_container).to receive(:exec) do |cmd, **|
        call_order << cmd
        [ [ "" ], [ "" ], 0 ]
      end

      described_class.new(project: project, commit_sha: commit_sha).run

      mkdir_index = call_order.index do |cmd|
        cmd.is_a?(Array) && cmd.first == "/usr/bin/mkdir" && cmd.include?("/workspace/log")
      end
      lockdown_index = call_order.index { |cmd| cmd == [ "/usr/bin/chmod", "-R", "a=rX", "/workspace" ] }

      expect(mkdir_index).not_to be_nil
      expect(lockdown_index).not_to be_nil
      expect(mkdir_index).to be < lockdown_index
    end

    it "grants the agent user write access to log/ and tmp/ only" do
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(mock_container).to have_received(:exec).with(
        [ "/usr/bin/chown", "-R", "agent:agent", "/workspace/log", "/workspace/tmp" ],
        hash_including(user: "root", Privileged: true)
      )
      expect(mock_container).to have_received(:exec).with(
        [ "/usr/bin/chmod", "-R", "u+rwX", "/workspace/log", "/workspace/tmp" ],
        hash_including(user: "root", Privileged: true)
      )
    end

    context "when inspection exhausts the Rails directory setup deadline" do
      before do
        monotonic_time = 100.0
        inspections = 0
        allow(Process).to receive(:clock_gettime).and_call_original
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { monotonic_time }
        allow(Docker::Container).to receive(:get).with("collector123", {}, anything) do
          inspections += 1
          monotonic_time += 30 if inspections == 2
          mock_container
        end
      end

      # @spec KNOWLEDGE-017
      it "raises a retryable error without executing mkdir and cleans up" do
        expect {
          described_class.new(project: project, commit_sha: commit_sha).run
        }.to raise_error(
          Knowledge::ContainerizedRunner::ProvisionError,
          "Failed to create Rails writable directories: Trusted setup deadline exhausted"
        ) do |error|
          expect(error.cause).to be_a(Docker::Error::TimeoutError)
        end

        expect(mock_container).to have_received(:exec).once.with(
          [ "/usr/bin/chown", "-R", "root:root", "/workspace" ], anything
        )
        expect(Knowledge::CollectorRunner).not_to have_received(:call)
        expect(mock_container).to have_received(:stop)
        expect(mock_container).to have_received(:delete)
        expect(mock_volume).to have_received(:remove)
        expect(FileUtils).to have_received(:rm_rf).with("/tmp/paid-collector-test")
        expect(collector_run).to have_received(:release_container_lease!).with(token: "lease-token-abc")
      end
    end

    # @spec KNOWLEDGE-018
    it "sets Rails write permissions before handing ownership to the agent" do
      expect(mock_container).to receive(:exec).with(
        [ "/usr/bin/chmod", "-R", "a=rX", "/workspace" ],
        hash_including(user: "root", Privileged: true)
      ).ordered.and_return([ [], [], 0 ])
      expect(mock_container).to receive(:exec).with(
        [ "/usr/bin/chmod", "-R", "u+rwX", "/workspace/log", "/workspace/tmp" ],
        hash_including(user: "root", Privileged: true)
      ).ordered.and_return([ [], [], 0 ])
      expect(mock_container).to receive(:exec).with(
        [ "/usr/bin/chown", "-R", "agent:agent", "/workspace/log", "/workspace/tmp" ],
        hash_including(user: "root", Privileged: true)
      ).ordered.and_return([ [], [], 0 ])

      expect(described_class.new(project: project, commit_sha: commit_sha).run).to eq(runner_result)
    end

    # @spec KNOWLEDGE-017 KNOWLEDGE-018
    it "raises ProvisionError when mkdir of Rails writable dirs fails" do
      allow(mock_container).to receive(:exec)
        .with([ "/usr/bin/mkdir", "-p", "/workspace/log", "/workspace/tmp" ], hash_including(user: "root", Privileged: true))
        .and_return([ [ "" ], [ "Permission denied" ], 1 ])

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        /Failed to create Rails writable directories/
      )
    end

    # @spec KNOWLEDGE-017 KNOWLEDGE-018
    it "raises ProvisionError when chown of Rails writable dirs fails" do
      allow(mock_container).to receive(:exec)
        .with([ "/usr/bin/chown", "-R", "agent:agent", "/workspace/log", "/workspace/tmp" ], hash_including(user: "root", Privileged: true))
        .and_return([ [ "" ], [ "Operation not permitted" ], 1 ])

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        /Failed to set Rails writable directory ownership/
      )
    end

    # @spec KNOWLEDGE-017 KNOWLEDGE-018
    it "raises ProvisionError when chmod of Rails writable dirs fails" do
      allow(mock_container).to receive(:exec)
        .with([ "/usr/bin/chmod", "-R", "u+rwX", "/workspace/log", "/workspace/tmp" ], hash_including(user: "root", Privileged: true))
        .and_return([ [ "" ], [ "Operation not permitted" ], 1 ])

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        "Failed to grant Rails writable directory permissions: " \
        "Trusted setup exited with 1 stderr: Operation not permitted"
      )
      expect(Knowledge::CollectorRunner).not_to have_received(:call)
      expect(mock_container).not_to have_received(:exec).with(
        [ "/usr/bin/chown", "-R", "agent:agent", "/workspace/log", "/workspace/tmp" ], anything
      )
      expect(mock_container).to have_received(:delete).with(force: true)
      expect(mock_volume).to have_received(:remove)
    end

    # @spec KNOWLEDGE-017 KNOWLEDGE-018
    # Regression for #6516: the workspace-ownership chown failure was wrapped as
    # the base ContainerError, which collector jobs treat as terminal instead of
    # retrying. Classifying it as ProvisionError routes it into the bounded
    # collector-job retry policy alongside container create/start failures.
    it "raises ProvisionError when chown fails during seeding" do
      allow(mock_container).to receive(:exec)
        .with([ "/usr/bin/chown", "-R", "root:root", "/workspace" ], hash_including(user: "root", Privileged: true))
        .and_return([ [ "" ], [ "Operation not permitted" ], 1 ])

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        /Failed to set workspace ownership/
      )
    end

    # @spec KNOWLEDGE-018
    # Regression: a dropped Docker API socket during a setup exec raises a
    # raw Excon::Error, not a Docker::Error::DockerError. It must classify
    # the same as a Docker fault so the collector job retries.
    it "raises ProvisionError when an Excon fault interrupts a setup exec" do
      allow(mock_container).to receive(:exec)
        .with([ "/usr/bin/chown", "-R", "root:root", "/workspace" ], hash_including(user: "root", Privileged: true))
        .and_raise(Excon::Error::Socket.new(StandardError.new("connection reset")))

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        /Failed to set workspace ownership.*connection reset/
      )
    end

    # @spec KNOWLEDGE-017 KNOWLEDGE-018
    it "raises ProvisionError when chmod fails during seeding" do
      allow(mock_container).to receive(:exec)
        .with([ "/usr/bin/chmod", "-R", "a=rX", "/workspace" ], hash_including(user: "root", Privileged: true))
        .and_return([ [ "" ], [ "Operation not permitted" ], 1 ])

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        /Failed to set workspace permissions/
      )
    end

    it "writes database.yml stub before locking workspace permissions" do
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(mock_container).to have_received(:exec).with(
        [ "/bin/sh", "-c", a_string_including("config/database.yml") ],
        hash_including(user: "root", Privileged: true)
      )
    end

    it "guards stub write behind file-existence and symlink checks" do
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(mock_container).to have_received(:exec).with(
        [ "/bin/sh", "-c", a_string_including("if [ -f '/workspace/config/database.yml' ] && [ ! -L '/workspace/config/database.yml' ]") ],
        hash_including(user: "root", Privileged: true)
      )
    end

    # @spec KNOWLEDGE-018
    it "reports the Docker failure when database.yml stub writing fails" do
      allow(mock_container).to receive(:exec)
        .with([ "/bin/sh", "-c", a_string_including("database.yml") ], hash_including(user: "root", Privileged: true))
        .and_return([ [], [ "write error" ], 1 ])

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        "Failed to write database.yml stub: Trusted setup exited with 1 stderr: write error"
      )
    end

    it "writes database.yml stub between mkdir and chmod" do
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(mock_container).to have_received(:exec).with(
        [ "/usr/bin/mkdir", "-p", "/workspace/log", "/workspace/tmp" ], hash_including(user: "root", Privileged: true)
      ).ordered
      expect(mock_container).to have_received(:exec).with(
        [ "/bin/sh", "-c", a_string_including("database.yml") ], hash_including(user: "root", Privileged: true)
      ).ordered
      expect(mock_container).to have_received(:exec).with(
        [ "/usr/bin/chmod", "-R", "a=rX", "/workspace" ], hash_including(user: "root", Privileged: true)
      ).ordered
    end

    # @spec KNOWLEDGE-017
    it "classifies Docker faults from seed_workspace! as retryable provisioning failures" do
      allow(mock_container).to receive(:archive_in_stream)
        .and_raise(Docker::Error::ServerError.new("daemon error"))

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        /Failed to seed workspace.*daemon error/
      )
    end

    # A collector container can stop running between provisioning and the
    # setup commands (host pressure, daemon restart). That is a transient
    # infrastructure fault, so it must reach the collector job's bounded
    # retry policy instead of failing the collection terminally.
    # @spec KNOWLEDGE-017
    it "classifies a collector container that stopped running during seeding as a provisioning failure" do
      allow(mock_container).to receive(:exec)
        .with([ "/usr/bin/chown", "-R", "root:root", "/workspace" ], hash_including(user: "root", Privileged: true))
        .and_raise(Docker::Error::ServerError.new('{"message":"container collector123 is not running"}'))

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        /Failed to set workspace ownership.*is not running/
      )
    end

    # @spec KNOWLEDGE-017
    # Regression: a dropped Docker API socket during archive streaming raises
    # a raw Excon::Error, not a Docker::Error::DockerError (docker-api only
    # wraps HTTP status failures). It must classify the same as a Docker
    # fault so the collector job retries instead of failing terminally.
    it "classifies Excon faults from seed_workspace! as retryable provisioning failures" do
      allow(mock_container).to receive(:archive_in_stream)
        .and_raise(Excon::Error::Socket.new(StandardError.new("connection reset")))

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        /Failed to seed workspace.*connection reset/
      )
    end

    # @spec KNOWLEDGE-017
    it "keeps a missing host tar executable terminal" do
      allow(Open3).to receive(:popen3)
        .with("tar", "-cf", "-", "-C", "/tmp/paid-collector-test", ".")
        .and_raise(Errno::ENOENT, "No such file or directory - tar")

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(/Failed to seed workspace.*No such file or directory - tar/) do |error|
        expect(error.class).to eq(Knowledge::ContainerizedRunner::ContainerError)
      end
    end

    it "raises ContainerError when tar fails" do
      failed_status = instance_double(Process::Status, success?: false, exitstatus: 1)
      failed_wait_thr = instance_double(Thread, value: failed_status)
      tar_stdout = instance_double(IO, read: nil, binmode: nil)
      tar_stderr = instance_double(IO, read: "tar: /nonexistent: No such file or directory")
      allow(Open3).to receive(:popen3)
        .with("tar", "-cf", "-", "-C", "/tmp/paid-collector-test", ".")
        .and_yield(instance_double(IO), tar_stdout, tar_stderr, failed_wait_thr)

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ContainerError,
        /tar failed \(exit 1\) stderr: tar: \/nonexistent/
      )
    end

    it "passes container_runner in options to CollectorRunner" do
      runner = described_class.new(project: project, commit_sha: commit_sha)

      allow(Knowledge::CollectorRunner).to receive(:call) do |args|
        expect(args[:options][:container_runner]).to eq(runner)
        runner_result
      end

      runner.run
    end

    it "exposes host_repo_dir for file access by collectors" do
      runner = described_class.new(project: project, commit_sha: commit_sha)

      allow(Knowledge::CollectorRunner).to receive(:call) do |args|
        expect(args[:options][:container_runner].host_repo_dir).to eq("/tmp/paid-collector-test")
        runner_result
      end

      runner.run
    end

    it "cleans up the container, volume, and host repo after execution" do
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(mock_container).to have_received(:stop)
      expect(mock_container).to have_received(:delete)
      expect(mock_volume).to have_received(:remove).with(force: true)
      expect(FileUtils).to have_received(:rm_rf).with("/tmp/paid-collector-test")
    end

    # @spec KNOWLEDGE-019
    it "releases the collector lease once the container is confirmed removed" do
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(collector_run).to have_received(:release_container_lease!).with(token: "lease-token-abc")
    end

    # @spec KNOWLEDGE-019
    # Regression: if cleanup released the lease while delete_container was still
    # failing, the surviving container's label token could never match the
    # (now-cleared) owner, so the janitor would log it as unknown forever
    # instead of removing it after expiry. Retain the lease on delete failure.
    it "retains the collector lease when container deletion fails so a later sweep can recover it" do
      allow(mock_container).to receive(:delete).and_raise(
        Docker::Error::ServerError.new("daemon unavailable")
      )
      allow(Rails.logger).to receive(:warn)

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.not_to raise_error

      expect(collector_run).not_to have_received(:release_container_lease!)
      expect(Rails.logger).to have_received(:warn).with(
        hash_including(message: "knowledge.containerized_runner.cleanup_container.retained")
      )
    end

    # @spec KNOWLEDGE-019
    it "releases the collector lease when the container is already gone" do
      allow(mock_container).to receive(:delete).and_raise(
        Docker::Error::NotFoundError.new("no such container")
      )

      described_class.new(project: project, commit_sha: commit_sha).run

      expect(collector_run).to have_received(:release_container_lease!).with(token: "lease-token-abc")
    end

    it "logs a warning when volume cleanup fails with a non-NotFound error" do
      allow(mock_volume).to receive(:remove).and_raise(
        Docker::Error::ServerError.new("volume in use")
      )
      allow(Rails.logger).to receive(:warn)

      described_class.new(project: project, commit_sha: commit_sha).run

      expect(Rails.logger).to have_received(:warn).with(
        hash_including(
          message: "knowledge.containerized_runner.cleanup_workspace_volume.failed",
          project_id: 42,
          error_class: "Docker::Error::ServerError"
        )
      )
    end

    it "cleans up even when CollectorRunner raises" do
      allow(Knowledge::CollectorRunner).to receive(:call).and_raise(RuntimeError, "boom")

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(RuntimeError, "boom")

      expect(mock_container).to have_received(:delete)
      expect(mock_volume).to have_received(:remove).with(force: true)
      expect(FileUtils).to have_received(:rm_rf).with("/tmp/paid-collector-test")
    end

    it "does not expose API keys or proxy URLs" do
      described_class.new(project: project, commit_sha: commit_sha).run

      config = nil
      allow(Docker::Container).to receive(:create) { |cfg| config = cfg; mock_container }
      described_class.new(project: project, commit_sha: commit_sha).run

      env = config["Env"]
      expect(env).not_to include(a_string_matching(/PROXY_TOKEN/))
      expect(env).not_to include(a_string_matching(/ANTHROPIC/))
      expect(env).not_to include(a_string_matching(/OPENAI/))
      expect(env).not_to include(a_string_matching(/API_KEY/))
    end

    it "starts on bridge so routes collection can temporarily enable network" do
      config = nil
      allow(Docker::Container).to receive(:create) { |cfg| config = cfg; mock_container }
      described_class.new(project: project, commit_sha: commit_sha).run

      expect(config.dig("HostConfig", "NetworkMode")).to eq("bridge")
    end

    it "disconnects bridge before collectors run" do
      mock_bridge_network = instance_double(Docker::Network, disconnect: true)
      allow(Docker::Network).to receive(:get).with("bridge").and_return(mock_bridge_network)

      described_class.new(project: project, commit_sha: commit_sha).run

      expect(mock_bridge_network).to have_received(:disconnect).with("collector123")
    end

    # @spec KNOWLEDGE-017
    it "classifies a transport fault while disconnecting after seeding as provisioning failure" do
      allow(mock_bridge_network).to receive(:disconnect)
        .and_raise(Excon::Error::Socket.new(StandardError.new("connection reset")))

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        /Failed to disconnect network: connection reset/
      )
    end

    # Regression: the container can stop running (host memory pressure, daemon
    # restart) after seed_workspace! completes but before this disconnect
    # runs. That is the same transient infrastructure fault seed_workspace!
    # already classifies as a provisioning failure, so it must also reach the
    # collector job's bounded retry policy rather than failing the
    # collection terminally.
    # @spec KNOWLEDGE-017
    it "raises ProvisionError when the container stops running before network disconnect" do
      allow(mock_bridge_network).to receive(:disconnect)
        .and_raise(Docker::Error::NotFoundError.new("No such container: collector123"))

      expect {
        described_class.new(project: project, commit_sha: commit_sha).run
      }.to raise_error(
        Knowledge::ContainerizedRunner::ProvisionError,
        /No such container/
      )
    end

    it "uses a named volume instead of a host bind mount" do
      config = nil
      allow(Docker::Container).to receive(:create) { |cfg| config = cfg; mock_container }
      described_class.new(project: project, commit_sha: commit_sha).run

      binds = config.dig("HostConfig", "Binds")
      expect(binds.first).to match(%r{\Apaid-collector-42-[a-f0-9]{8}:/workspace:rw\z})
    end

    # Regression: Docker's default tmpfs flags include noexec, which makes
    # mkmf's File.executable? check fail when bundle install builds native
    # gem extensions in /tmp — surfacing as a misleading "compiler failed
    # to generate an executable file" error during routes collection.
    it "mounts /tmp tmpfs with exec so bundle install can build native gems" do
      config = nil
      allow(Docker::Container).to receive(:create) { |cfg| config = cfg; mock_container }
      described_class.new(project: project, commit_sha: commit_sha).run

      tmp_options = config.dig("HostConfig", "Tmpfs", "/tmp")
      expect(tmp_options.split(",")).to include("exec")
    end

    # Regression: BUNDLE_PATH=/tmp/bundle means the routes collector unpacks
    # the target repo's full gem set into /tmp. Rails 8 apps commonly ship
    # 300–600MB of gems; an undersized /tmp surfaces as ENOSPC during
    # bundle install and leaves routes collection broken even after the
    # OOM fix. 2GB fits large gem sets with room for transient build files.
    it "sizes /tmp tmpfs large enough for a target Rails app's gem set" do
      config = nil
      allow(Docker::Container).to receive(:create) { |cfg| config = cfg; mock_container }
      described_class.new(project: project, commit_sha: commit_sha).run

      tmp_options = config.dig("HostConfig", "Tmpfs", "/tmp").split(",")
      size_option = tmp_options.find { |opt| opt.start_with?("size=") }
      expect(size_option).to eq("size=#{2 * 1024 * 1024 * 1024}")
    end
  end

  describe "network_mode validation" do
    let(:runner_result) do
      { project_version: Object.new, results: [] }
    end

    before do
      allow(Knowledge::CollectorRunner).to receive(:call).and_return(runner_result)
    end

    it "accepts network_mode: none" do
      expect {
        described_class.new(project: project, commit_sha: commit_sha, options: { network_mode: "none" }).run
      }.not_to raise_error
    end

    it "accepts network_mode: bridge" do
      expect {
        described_class.new(project: project, commit_sha: commit_sha, options: { network_mode: "bridge" }).run
      }.not_to raise_error
    end

    it "rejects invalid network_mode" do
      expect {
        described_class.new(project: project, commit_sha: commit_sha, options: { network_mode: "host" }).run
      }.to raise_error(Knowledge::ContainerizedRunner::ContainerError, /Invalid network_mode/)
    end
  end

  describe "#connect_network! and #disconnect_network!" do
    let(:runner_result) do
      { project_version: Object.new, results: [] }
    end

    before do
      allow(Knowledge::CollectorRunner).to receive(:call).and_return(runner_result)
    end

    it "connects and disconnects the container from the bridge network" do
      runner = described_class.new(project: project, commit_sha: commit_sha)

      allow(Knowledge::CollectorRunner).to receive(:call) do |args|
        cr = args[:options][:container_runner]
        cr.connect_network!
        cr.disconnect_network!
        runner_result
      end

      runner.run

      expect(mock_bridge_network).to have_received(:connect).with("collector123")
      expect(mock_bridge_network).to have_received(:disconnect).twice
    end

    it "raises ContainerError when connect_network! is called without a container" do
      runner = described_class.new(project: project, commit_sha: commit_sha)
      expect { runner.connect_network! }.to raise_error(
        Knowledge::ContainerizedRunner::ContainerError, /not provisioned/
      )
    end

    it "treats Docker already-connected errors as idempotent success" do
      runner = described_class.new(project: project, commit_sha: commit_sha)
      runner.instance_variable_set(:@container, mock_container)
      runner.instance_variable_set(:@network_connected, false)
      allow(mock_bridge_network).to receive(:connect).and_raise(
        Docker::Error::ServerError.new("endpoint with name collector123 already exists in network bridge")
      )

      expect { runner.connect_network! }.not_to raise_error
    end

    it "raises a clear error when connect_network! is used with network_mode none" do
      runner = described_class.new(project: project, commit_sha: commit_sha, options: { network_mode: "none" })
      runner.instance_variable_set(:@container, mock_container)

      expect { runner.connect_network! }.to raise_error(
        Knowledge::ContainerizedRunner::ContainerError,
        /network_mode=none/
      )
    end

    it "raises ContainerError when disconnect_network! is called without a container" do
      runner = described_class.new(project: project, commit_sha: commit_sha)
      expect { runner.disconnect_network! }.to raise_error(
        Knowledge::ContainerizedRunner::ContainerError, /not provisioned/
      )
    end

    it "treats Docker already-disconnected errors as idempotent success" do
      runner = described_class.new(project: project, commit_sha: commit_sha)
      runner.instance_variable_set(:@container, mock_container)
      runner.instance_variable_set(:@network_connected, true)
      allow(mock_bridge_network).to receive(:disconnect).and_raise(
        Docker::Error::ServerError.new("container collector123 is not connected to network bridge")
      )

      expect { runner.disconnect_network! }.not_to raise_error
    end
  end

  describe "input validation" do
    it "rejects invalid commit SHA" do
      expect {
        described_class.new(
          project: project,
          commit_sha: "not-a-sha; rm -rf /"
        ).run
      }.to raise_error(Knowledge::ContainerizedRunner::InvalidCloneError, /Invalid commit SHA/)
    end

    it "rejects invalid project name" do
      bad_project = Struct.new(:id, :full_name).new(42, "owner/repo; echo pwned")

      expect {
        described_class.new(
          project: bad_project,
          commit_sha: commit_sha
        ).run
      }.to raise_error(Knowledge::ContainerizedRunner::InvalidCloneError, /Invalid project name/)
    end

    it "accepts valid 40-hex commit SHA" do
      runner_result = {
        project_version: Object.new,
        results: []
      }
      allow(Knowledge::CollectorRunner).to receive(:call).and_return(runner_result)

      expect {
        described_class.new(project: project, commit_sha: "abcdef1234567890abcdef1234567890abcdef12").run
      }.not_to raise_error
    end
  end

  describe "#execute" do    it "runs a command inside the container and returns stdout" do
      runner_result = { project_version: Object.new, results: [] }
      runner = described_class.new(project: project, commit_sha: commit_sha)

      allow(Knowledge::CollectorRunner).to receive(:call) do |args|
        container_runner = args[:options][:container_runner]
        allow(mock_container).to receive(:exec).and_return([ [ "hello world" ], [ "" ], 0 ])
        result = container_runner.execute("echo hello world")
        expect(result).to eq("hello world")
        runner_result
      end

      runner.run
    end

    it "passes exec environment variables to Docker" do
      runner_result = { project_version: Object.new, results: [] }
      runner = described_class.new(project: project, commit_sha: commit_sha)

      allow(Knowledge::CollectorRunner).to receive(:call) do |args|
        container_runner = args[:options][:container_runner]
        allow(mock_container).to receive(:exec)
          .with([ "echo", "hello" ], hash_including(wait: 300, Env: [ "FOO=bar" ]))
          .and_return([ [ "hello" ], [ "" ], 0 ])
        expect(container_runner.execute([ "echo", "hello" ], env: { "FOO" => "bar" })).to eq("hello")
        runner_result
      end

      runner.run
    end

    it "raises ContainerError when command fails" do
      runner_result = { project_version: Object.new, results: [] }
      runner = described_class.new(project: project, commit_sha: commit_sha)

      allow(Knowledge::CollectorRunner).to receive(:call) do |args|
        container_runner = args[:options][:container_runner]
        allow(mock_container).to receive(:exec).and_return([ [ "" ], [ "error msg" ], 1 ])
        expect { container_runner.execute("bad command") }.to raise_error(
          Knowledge::ContainerizedRunner::ContainerError, /Command failed/
        )
        runner_result
      end

      runner.run
    end

    it "redacts secret env values from command failures" do
      runner_result = { project_version: Object.new, results: [] }
      runner = described_class.new(project: project, commit_sha: commit_sha)

      allow(Knowledge::CollectorRunner).to receive(:call) do |args|
        container_runner = args[:options][:container_runner]
        allow(mock_container).to receive(:exec).and_return([
          [ "" ],
          [ "fatal: repository 'https://x-access-token:secret123@github.com/owner/private.git/' not found" ],
          1
        ])
        expect {
          container_runner.execute("bad command", env: { "PAID_GITHUB_TOKEN" => "secret123" })
        }.to raise_error(
          Knowledge::ContainerizedRunner::ContainerError,
          /x-access-token:\[REDACTED\]@github\.com/
        )
        runner_result
      end

      runner.run
    end

    it "raises ContainerError when container is not provisioned" do
      runner = described_class.new(project: project, commit_sha: commit_sha)
      expect { runner.execute("echo test") }.to raise_error(
        Knowledge::ContainerizedRunner::ContainerError, /not provisioned/
      )
    end
  end

  def stub_fetch_timeout
    allow(Timeout).to receive(:timeout).and_yield
    allow(Timeout).to receive(:timeout)
      .with(described_class::HOST_FETCH_TIMEOUT_SECONDS)
      .and_raise(Timeout::Error, "execution expired")
    allow(Process).to receive(:getpgid).with(42_001).and_return(42_001)
    allow(Process).to receive(:kill)
  end
end
