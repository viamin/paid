# frozen_string_literal: true

require "rspec"
require_relative "../../../bin/lib/rolling_worker_handoff"
require "open3"
require "tmpdir"
require_relative "../../../bin/lib/worker_admission_slot_supplier"

RSpec.describe "Rolling worker handoff" do # rubocop:disable RSpec/DescribeClass
  let(:root) { File.expand_path("../../..", __dir__) }
  let(:profiles) { { "agent" => profile } }
  let(:profile) do
    { "workflow_slots" => 4, "activity_slots" => 2, "local_activity_slots" => 2,
      "workflow_task_polls" => 4, "activity_task_polls" => 2 }
  end

  # @spec TEMPORAL-ORCHESTRATION-028
  it "preserves active ownership through handoff, interruption and rollback" do
    output, status = Open3.capture2e(
      { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", File.join(root, "spec/support/rolling_worker_handoff_cases.py")
    )
    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end

  # @spec TEMPORAL-ORCHESTRATION-027 TEMPORAL-ORCHESTRATION-028
  it "verifies Ruby boot pool and gate identities with the Ruby controller" do
    Dir.mktmpdir("boot-identity") do |directory|
      identity = Paid::WorkerAdmission.boot_identity(workspace: root, revision: "a" * 40, profiles:,
        slot_pool_directory: directory, readiness_file: File.join(directory, "ready"),
        slot_pool_identity: Paid::WorkerAdmission.slot_pool_identity(directory:, profiles:),
        deployment_revision: "source", service_identity: "b" * 64)
      controller = Paid::WorkerAdmission::RollingWorkerIdentity
      expect do
        controller.pool_check(identity.fetch("slot_pool"), "agent", profile)
        gate = identity.fetch("admission_gate")
        controller.file_identity(Paid::WorkerAdmission.lock_path(gate.fetch("readiness_file")), gate.values_at("device", "inode"))
      end.not_to raise_error
    end
  end

  describe Paid::WorkerAdmission::RollingWorkerLocks do
    subject(:locks) { described_class.new }

    let(:deadline) { Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1 }
    let(:error) { Paid::WorkerAdmission::AdmissionError }

    # @spec TEMPORAL-ORCHESTRATION-028
    it "does not treat an unstable descriptor inventory as quiescent" do
      observer = Class.new(described_class) do
        def inventory(_)
          @observations ||= [ [], [ "42" ], [ "42" ] ]
          @observations.shift
        end

        def descriptor_locks(path)
          path == "42" ? [ %w[FLOCK READ] ] : super
        end
      end

      expect(observer.new.quiescent?(Process.pid, deadline)).to be(false)
    end

    it "observes a shared lock even after its file is unlinked" do
      Tempfile.create("permit") do |file|
        File.unlink(file.path)
        file.flock(File::LOCK_SH)
        info = file.stat
        expected = [ "FLOCK", "READ", Process.pid, info.dev_major, info.dev_minor, info.ino ]
        expect(locks.descriptor_locks("/proc/self/fdinfo/#{file.fileno}")).to eq([ expected ])
      end
    end

    it "requires positive evidence of kernel lock visibility" do
      observer = Class.new(described_class) do
        def descriptor_locks(_) = []
      end
      expect { observer.new.quiescent?(Process.pid, deadline) }.to raise_error(error, /control/)
    end

    it "waits for a permit held by another thread to be released" do
      ready = Queue.new
      release = Queue.new
      worker = Thread.new do
        Tempfile.create("permit") do |file|
          file.flock(File::LOCK_SH)
          ready.push(true)
          release.pop
        end
      end
      ready.pop
      expect(locks.quiescent?(Process.pid, deadline)).to be(false)
      release.push(true)
      worker.join
      expect(locks.quiescent?(Process.pid, deadline)).to be(true)
    ensure
      release.push(true)
      worker.join
    end

    it "rejects malformed and incomplete kernel records" do
      Tempfile.create("fdinfo") do |file|
        [ "", "pos: 0\n", "pos: 0\nflags: 2\nmnt_id: 1\nino: 42\nlock: 1: FLOCK invalid\n" ].each do |text|
          File.write(file.path, text)
          expect { locks.descriptor_locks(file.path) }.to raise_error(error)
        end
      end
    end
  end
end
