# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::Build do # @spec CONTAINER-RUNTIME-064 CONTAINER-RUNTIME-065 CONTAINER-RUNTIME-076
  let(:project) { create(:project) }
  let(:record) { create(:review_dependency_build, project: project) }
  let(:backend) { Containers::Backends::LocalDocker.new }
  let(:container) { instance_double(Docker::Container, id: "owned-build-container") }
  let(:image) { instance_double(Docker::Image, id: "sha256:#{'a' * 64}") }

  before do
    FeatureFlags.enable!(:prepared_review_dependency_builds, project: project)
    allow(backend).to receive_messages(
      system_info: { "MemTotal" => 32.gigabytes, "NCPU" => 8, "PaidHostMemAvailable" => 16.gigabytes },
      list_containers: [], get_network: instance_double(Docker::Network), create_container: container, start_container: nil,
      commit_container: image, delete_container: nil
    )
    allow(backend).to receive(:exec_in_container).and_yield(:stdout, "complete").and_return([ "complete", "", 0 ])
    allow(backend).to receive(:backing_storage_observation) { { scope: "verified", available_bytes: 20.gigabytes, observed_at: Time.current } }
    allow(backend).to receive(:get_container).and_raise(Docker::Error::NotFoundError.new("gone"))
  end

  def monitor_exception_with_cleanup_conflict
    monitor_cleanup_started = Queue.new
    started = false
    await_monitor_cleanup = true
    allow(backend).to receive(:start_container) { started = true }
    allow(backend).to receive(:backing_storage_observation) do
      raise Docker::Error::ServerError, "monitor unavailable" if started

      { scope: "verified", available_bytes: 20.gigabytes, observed_at: Time.current }
    end
    allow(backend).to receive(:delete_container).with(container, force: true, deadline: 5) do
      monitor_cleanup_started << true
      raise Docker::Error::ConflictError, "already deleting"
    end
    allow(backend).to receive(:exec_in_container) do |_container, _command, **_options, &output|
      if await_monitor_cleanup
        Timeout.timeout(5) { monitor_cleanup_started.pop }
        await_monitor_cleanup = false
      end
      output.call(:stdout, "complete")
      [ "complete", "", 0 ]
    end
  end

  context "with scheduler-owned admission" do
    let(:reservation) { create(:execution_reservation, review_dependency_build: record) }
    let(:delivery_id) { SecureRandom.uuid }
    let(:permit) do
      ExecutionAdmission::ImagePermit.for_delivery(build: record, reservation_id: reservation.id,
        generation: reservation.generation, job_id: delivery_id)
    end

    before do
      FeatureFlags.enable!(:central_execution_admission, project: project)
      record.update!(dependency_key: ReviewDependencyImages::Manifest.new(record.manifest).key)
      record.update!(receipt: record.receipt.merge("execution_identity" => record.execution_identity, "attempt_consumed" => false))
      reservation.update!(state: "waiting")
      reservation.update!(state: "admitted", admitted_at: Time.current, dispatch_job_id: delivery_id)
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
    it "executes one admitted delivery and releases only after verified cleanup" do
      described_class.call(build: record, backend: backend, execution_permit: permit)

      expect(record.reload.status).to eq("succeeded"), record.receipt.inspect
      expect(reservation.reload.state).to eq("released")
      expect(reservation.execution_deadline_at).to eq(reservation.started_at + 2700.seconds)
      expect(reservation.cleanup_verified_at).to be_present
      expect(backend).to have_received(:create_container).once
    end

    # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-006
    it "returns a pre-start capacity deferral to the original unspent request" do
      original_expiry = reservation.reload.request_expires_at
      allow(backend).to receive(:backing_storage_observation).and_return({ reason: "unverified" })

      described_class.call(build: record, backend: backend, execution_permit: permit)

      expect(reservation.reload).to have_attributes(state: "requested", started_at: nil,
        execution_deadline_at: nil, dispatch_job_id: nil, request_expires_at: original_expiry)
      expect(record.reload).to have_attributes(status: "pending_admission", started_at: nil)
      expect(record.receipt["attempt_consumed"]).to be(false)
      expect(backend).not_to have_received(:create_container)
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
    it "retains scheduler ownership when container cleanup is uncertain" do
      allow(backend).to receive(:delete_container).and_raise(Docker::Error::ServerError.new("unavailable"))
      allow(backend).to receive(:get_container).and_return(container)

      described_class.call(build: record, backend: backend, execution_permit: permit)

      expect(reservation.reload.state).to eq("cleanup_pending")
      expect(reservation.cleanup_verified_at).to be_nil
      expect(record.reload.receipt["cleanup_verified"]).to be(false)
      expect(ReviewDependencyBuild.active).to include(record)
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
    it "rejects direct execution without a scheduler permit" do
      expect { described_class.call(build: record, backend: backend) }
        .to raise_error(ArgumentError, "Scheduler-owned images require an execution permit")

      expect(backend).not_to have_received(:create_container)
      expect(reservation.reload.started_at).to be_nil
    end

    # @spec EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-010
    it "preserves an active permit when new image admissions are disabled" do
      allow(backend).to receive(:exec_in_container) do |*_arguments, **_options, &output|
        FeatureFlags.disable!(:central_execution_admission, project: project)
        FeatureFlags.disable!(:prepared_review_dependency_builds, project: project)
        output.call(:stdout, "complete")
        [ "complete", "", 0 ]
      end

      described_class.call(build: record, backend: backend, execution_permit: permit)

      expect(record.reload.status).to eq("succeeded"), record.receipt.inspect
      expect(reservation.reload.state).to eq("released")
      expect(backend).to have_received(:commit_container).once
    end

    # @spec EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-010
    it "lets an active image finish when its account pauses new scheduling" do
      allow(backend).to receive(:exec_in_container) do |*_arguments, **_options, &output|
        record.account.update!(scheduler_paused_at: Time.current)
        output.call(:stdout, "complete")
        [ "complete", "", 0 ]
      end

      described_class.call(build: record, backend: backend, execution_permit: permit)

      expect(record.reload.status).to eq("succeeded"), record.receipt.inspect
      expect(reservation.reload.state).to eq("released")
      expect(backend).to have_received(:commit_container).once
    end
  end

  it "binds the approved resource limits to the recipe identity" do
    original = described_class.recipe_digest
    stub_const("ReviewDependencyBuild::LIMITS", ReviewDependencyBuild::LIMITS.merge("timeout_seconds" => 901))
    expect(described_class.recipe_digest).not_to eq(original)
  end

  it "never repeats a terminal attempt" do
    record.update!(status: "failed")
    expect(described_class.call(build: record, backend: backend)).to eq(record)
    expect(backend).not_to have_received(:create_container)
  end

  it "builds once with finite isolation limits and verifies owned cleanup" do
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("succeeded"), record.receipt.inspect
    expect(record.receipt).to include("cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => image.id, "network_enforcement" => "public_http_https_only")
    expect(backend).to have_received(:create_container).with(hash_including("Image" => record.base_image, "HostConfig" => hash_including("Memory" => 3.gigabytes, "CpuQuota" => 100_000, "PidsLimit" => 128, "Sysctls" => { "net.ipv6.conf.all.disable_ipv6" => "1" })), deadline: a_value <= ReviewDependencyBuild::TIMEOUT_SECONDS)
    expect(backend).to have_received(:delete_container).with(container, force: true, deadline: 10)
    expect(backend).to have_received(:exec_in_container).with(container, anything, hash_including(user: "1001:1001", wait: a_value > 60, "Env" => array_including("BUNDLE_PATH=/opt/paid-review-dependencies/bundle"), deadline: a_value <= ReviewDependencyBuild::TIMEOUT_SECONDS))
  end

  it "retains failure and never commits after a nonzero install result" do
    allow(backend).to receive(:exec_in_container).and_return([ "", "failure", 1 ])
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("failed")
    expect(record.receipt).to include("last_exit_code" => 1, "cleanup_verified" => true)
    expect(backend).not_to have_received(:commit_container)
    described_class.call(build: record, backend: backend)
    expect(backend).to have_received(:create_container).once
  end

  # @spec CONTAINER-RUNTIME-065
  it "refuses to commit when the admitted native verification fails" do
    allow(backend).to receive(:exec_in_container) do |_container, argv, **_options, &output|
      failed = argv.last.include?("worker_admission_native_spec.rb")
      output.call(:stdout, failed ? "native verification failed" : "complete")
      [ "", "", failed ? 1 : 0 ]
    end

    described_class.call(build: record, backend: backend)

    expect(record.reload).to have_attributes(status: "failed")
    expect(record.receipt).to include("last_exit_code" => 1, "cleanup_verified" => true)
    expect(backend).not_to have_received(:commit_container)
    expect(backend).to have_received(:create_container).once
  end

  it "retains bounded diagnostics through the existing secret scrubber" do
    secret = "ghp_" + "a" * 36
    allow(backend).to receive(:exec_in_container).and_yield(:stdout, "package error #{secret}").and_return([ "package error #{secret}", "", 1 ])
    described_class.call(build: record, backend: backend)
    expect(record.receipt.to_json).not_to include(secret)
    expect(record.receipt.fetch("phases").first.fetch("output_tail")).to include("REDACTED")
  end

  it "terminates owned work after a transport timeout" do
    allow(backend).to receive(:exec_in_container).and_raise(Docker::Error::TimeoutError.new("deadline"))
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("failed")
    expect(backend).to have_received(:delete_container).with(container, force: true, deadline: 10)
  end

  # @spec CONTAINER-RUNTIME-076
  it "records the commit response failure before cleanup" do
    allow(backend).to receive(:commit_container).and_raise(Docker::Error::TimeoutError.new("response deadline"))

    described_class.call(build: record, backend: backend)

    expect(record.reload.receipt.fetch("response_failed_at")).to be_present
  end

  it "does not accept an artifact when cleanup fails" do
    allow(backend).to receive(:delete_container).and_raise(Docker::Error::ServerError.new("cleanup unavailable"))
    allow(backend).to receive(:get_container).and_return(container)
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("failed")
    expect(record.receipt).to include("cleanup_verified" => false,
      "cleanup_error_class" => "Docker::Error::ServerError")
  end

  it "finalizes a monitor failure while retaining its concurrent cleanup failure" do
    build = described_class.new(record, backend)
    allow(build).to receive(:monitor_storage) do
      build.instance_variable_set(:@monitor_error, Docker::Error::ServerError.new("monitor unavailable"))
      build.instance_variable_set(:@monitor_cleanup_error, Docker::Error::ConflictError.new("already deleting"))
      build.instance_variable_set(:@storage_failure, "Preparation monitoring failed or execution was disabled")
    end
    allow(backend).to receive(:delete_container).and_raise(Docker::Error::ConflictError.new("already deleting"))
    allow(backend).to receive(:get_container).and_raise(Docker::Error::NotFoundError.new("gone"))

    expect { build.call }.not_to raise_error

    receipt = record.reload.receipt
    expect(record.status).to eq("failed")
    expect(receipt).to include("attempt_consumed" => true, "cleanup_verified" => true,
      "monitor_error_class" => "Docker::Error::ServerError",
      "monitor_cleanup_error_class" => "Docker::Error::ConflictError")
    expect(receipt).to include("error_message" => "Preparation monitoring failed or execution was disabled",
      "last_exit_code" => 0)
    expect(receipt.fetch("phases")).to all(include("exit_code" => 0, "output_complete" => true))
    expect(receipt.fetch("phases")).to have_attributes(size: 3)
    expect(backend).not_to have_received(:commit_container)
  end

  # @spec CONTAINER-RUNTIME-065
  it "finalizes a monitor-thread exception and retains its cleanup conflict" do
    stub_const("ReviewDependencyImages::Build::MONITOR_INTERVAL_SECONDS", 0.05)
    monitor_exception_with_cleanup_conflict

    expect { described_class.call(build: record, backend: backend) }.not_to raise_error

    receipt = record.reload.receipt
    expect(record.status).to eq("failed")
    expect(receipt).to include("attempt_consumed" => true, "cleanup_verified" => true,
      "monitor_error_class" => "Docker::Error::ServerError",
      "monitor_cleanup_error_class" => "Docker::Error::ConflictError")
    expect(receipt).to include("error_message" => "Preparation monitoring failed or execution was disabled",
      "last_exit_code" => 0)
    expect(receipt.fetch("phases")).to all(include("exit_code" => 0, "output_complete" => true))
    expect(receipt.fetch("phases")).to have_attributes(size: 3)
    expect(backend).not_to have_received(:commit_container)
  end

  it "verifies cleanup after a concurrent deletion conflict" do
    allow(backend).to receive(:delete_container).and_raise(Docker::Error::ConflictError.new("already deleting"))
    allow(backend).to receive(:get_container).and_raise(Docker::Error::NotFoundError.new("gone"))

    described_class.call(build: record, backend: backend)

    expect(record.reload).to have_attributes(status: "succeeded")
    expect(record.receipt).to include("cleanup_verified" => true,
      "cleanup_error_class" => "Docker::Error::ConflictError")
    expect(backend).to have_received(:get_container).with(container.id)
  end

  it "records failure while propagating interruption" do
    allow(backend).to receive(:exec_in_container).and_raise(Interrupt)
    expect { described_class.call(build: record, backend: backend) }.to raise_error(Interrupt)
    expect(record.reload.status).to eq("failed")
  end

  it "retains an unknown cleanup outcome after an indeterminate create" do
    allow(backend).to receive(:create_container).and_raise(Docker::Error::TimeoutError.new("create deadline"))
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("failed")
    expect(record.receipt["cleanup_verified"]).to be(false)
    expect(record.receipt["container_name"]).to start_with("paid-review-dependencies-#{record.id}-")
  end

  it "defers unknown storage before creating a container" do
    allow(backend).to receive(:backing_storage_observation).and_return({ reason: "unverified" })
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("deferred")
    expect(record.receipt).to include("cleanup_verified" => true, "attempt_consumed" => false)
    expect(backend).not_to have_received(:get_container)
    expect(backend).not_to have_received(:create_container)
  end

  it "stops excessive install output before it can fill control-plane memory" do
    allow(backend).to receive(:exec_in_container).and_yield(:stdout, "x" * (2.megabytes + 1)).and_return([ "", "", 0 ])
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("failed")
    expect(record.receipt.fetch("phases").first).to include("output_complete" => false, "exit_code" => nil)
    expect(backend).not_to have_received(:commit_container)
    expect(backend).to have_received(:delete_container).with(container, force: true, deadline: 10)
  end

  it "retains partial install diagnostics when the transport times out" do
    allow(backend).to receive(:exec_in_container) do |*args, **options, &block|
      block.call(:stdout, "compiling native extension")
      raise Docker::Error::TimeoutError, "deadline"
    end
    described_class.call(build: record, backend: backend)
    phase = record.reload.receipt.fetch("phases").first
    expect(phase).to include("output_complete" => false, "exit_code" => nil, "output_tail" => "compiling native extension")
  end

  it "never executes repository code when public-download isolation fails" do
    scripts = []
    allow(backend).to receive(:exec_in_container) do |_container, command, **_options, &block|
      scripts << command.last
      block.call(:stdout, "setup")
      [ "", "", command.last.include?("iptables -P OUTPUT DROP") ? 1 : 0 ]
    end
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("failed")
    expect(scripts.none? { |script| script.include?("bundle install") }).to be(true)
    expect(backend).not_to have_received(:commit_container)
  end

  context "when the storage monitor stops dependency installation" do
    let(:stop_requested) { Queue.new }
    let(:storage) { { scope: "verified", available_bytes: 4.gigabytes, observed_at: Time.current, private_detail: "omit this" } }

    before do
      started = false
      allow(backend).to receive(:start_container) { started = true }
      allow(backend).to receive(:backing_storage_observation) do
        started ? storage : { scope: "verified", available_bytes: 20.gigabytes, observed_at: Time.current }
      end
      allow(backend).to receive(:delete_container).with(container, force: true, deadline: 5) do
        stop_requested << true
        raise Docker::Error::TimeoutError, "monitor cleanup timeout"
      end
      allow(backend).to receive(:exec_in_container) do |_container, argv, **_options, &output|
        output.call(:stdout, "install output")
        if argv.last.include?("bundle install")
          Timeout.timeout(5) { stop_requested.pop }
          [ "", "", 137 ]
        else
          [ "", "", 0 ]
        end
      end
      described_class.call(build: record, backend: backend)
    end

    # @spec CONTAINER-RUNTIME-065
    it "retains the monitor stop reason separately from exit 137" do
      receipt = record.reload.receipt
      expect(record.status).to eq("failed")
      expect(receipt).to include("last_exit_code" => 137, "attempt_consumed" => true, "cleanup_verified" => true)
      expect(receipt.fetch("monitor_stop")).to include("reason" => "backing_storage_unavailable", "container_id" => container.id)
      expect(receipt.dig("monitor_stop", "requested_at")).to be_present
      expect(receipt.dig("monitor_stop", "storage")).to eq(storage.except(:private_detail).stringify_keys.as_json)
      expect(receipt.to_json).not_to include("omit this")
    end

    # @spec CONTAINER-RUNTIME-065
    it "retains the cleanup timeout without accepting an image or retrying" do
      expect(record.reload.receipt).to include("error_message" => "Dependency preparation exited 137",
        "monitor_cleanup_error_class" => "Docker::Error::TimeoutError")
      expect(backend).not_to have_received(:commit_container)
      described_class.call(build: record, backend: backend)
      expect(backend).to have_received(:create_container).once
    end
  end
end
