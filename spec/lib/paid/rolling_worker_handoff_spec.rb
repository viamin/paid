# frozen_string_literal: true

require "rspec"
require_relative "../../../bin/lib/rolling_worker_handoff"
require_relative "../../support/rolling_worker_helpers"
require "tmpdir"
require_relative "../../../bin/lib/worker_admission_slot_supplier"

RSpec.describe "Rolling worker handoff" do # rubocop:disable RSpec/DescribeClass
  let(:root) { File.expand_path("../../..", __dir__) }
  let(:profiles) { { "agent" => profile } }
  let(:profile) do
    { "workflow_slots" => 4, "activity_slots" => 2, "local_activity_slots" => 2,
      "workflow_task_polls" => 4, "activity_task_polls" => 2 }
  end

  describe Paid::WorkerAdmission::RollingWorkerHandoff do # @spec TEMPORAL-ORCHESTRATION-028
    include RollingWorkerHelpers

    before { setup_handoff }
    after { cleanup_handoff }

    it "keeps active work on timeout and retires only after release" do
      begin_drain
      expect(signals).to be_empty
      expect_fenced(original)
      expect_open(replacement)
      expect(controller.run(2)).to eq("complete")
      expect(signals).to contain_exactly(100, 101)
      expect(controller.run(2)).to eq("complete")
      expect(signals.size).to eq(2)
    end

    it "drains the replacement before reopening the original during rollback" do
      begin_drain
      hold(replacement) do
        expect(controller.run(0.02, rollback: true)).to eq("rollback_draining")
        expect_fenced(original)
        expect(signals).to be_empty
      end
      expect(controller.run(2, rollback: true)).to eq("rolled_back")
      expect_open(original)
      expect(signals).to contain_exactly(110, 111)
    end

    it "requires explicit compatibility, distinct paths and standby requests" do
      expect_deferred(controller(compatible: false), error)
      expect_deferred(controller(target: original), error)
      expect(File).not_to exist(journal)
      File.unlink(request(replacement.fetch("agent")))
      expect_deferred(controller, Errno::ENOENT)
      expect_open(original)
    end

    it "rejects missing pool metadata and a changed slot budget before fencing" do
      path = original.fetch("agent")
      marker = read(path)
      mutate(path) { |worker| worker.delete("slot_pool") }
      expect_deferred(controller, error)
      write(path, marker)
      mutate(replacement.fetch("agent")) { |worker| worker.fetch("profiles").fetch("agent")["activity_slots"] = 3 }
      expect_deferred(controller, error)
      expect_open(original)
    end

    it "rejects malformed or public readiness before fencing" do
      path = replacement.fetch("poll")
      marker = read(path)
      write(path, "admission" => false)
      expect_deferred(controller, error)
      write(path, marker)
      File.chmod(0o644, path)
      expect_deferred(controller, error)
      expect_open(original)
    end

    it "does not remove a foreign request or fence another controller's replacement" do
      file = request(original.fetch("agent"))
      write(file, "generation" => "foreign")
      expect_deferred(controller, error)
      expect(read(file)).to eq("generation" => "foreign")
      File.unlink(file)
      begin_drain
      write(file, "generation" => "another-owner")
      expect_deferred(controller, error)
      expect_open(replacement)
    end

    it "refuses copied readiness and a replaced gate even when the old lock is held" do
      copied = described_class.readiness_paths(File.join(pool, "copied"))
      FileUtils.mkdir_p(File.join(pool, "copied"))
      original.each { |role, file| write(copied.fetch(role), read(file)) }
      hold do
        expect_deferred(controller(old: copied), error)
        replace_file(gate(original.fetch("agent")))
        expect_deferred(controller, error)
      end
    end

    it "checks source before fencing and again before retirement" do
      handoff = controller
      allow(handoff).to receive(:check_source).and_raise(error, "source changed")
      expect_deferred(handoff, error)
      expect_open(original)
      handoff = controller
      allow(handoff).to receive(:check_source) do
        raise error, "source changed" unless File.exist?(request(replacement.fetch("agent")))
      end
      expect_deferred(handoff, error)
      expect_fenced(replacement)
    end

    it "refuses a replacement boot that changed after the drain began" do
      begin_drain
      mutate(replacement.fetch("agent")) { |worker| worker["boot_id"] = SecureRandom.uuid }
      expect_deferred(controller, error)
      expect_fenced(replacement)
    end

    it "revalidates the complete cohort and refuses disappearance before quiescence" do
      begin_drain
      handoff = controller
      allow(handoff).to receive(:check_cohort).and_raise(error, "uncovered worker appeared")
      expect_deferred(handoff, error)
      identities.delete(100)
      expect_deferred(controller, error)
    end

    it "refuses an unknown journal phase" do
      begin_drain
      write(journal, record.merge("phase" => "unknown"))
      expect_deferred(controller, error)
      expect_fenced(original)
    end

    it "blocks another handoff until the first controller releases the shared pool" do
      third = publish("third", 210)
      second = controller(old: replacement, target: third, directory: File.join(pool, "second"))
      begin_drain
      expect_deferred(second, error)
      expect(controller.run(2)).to eq("complete")
      expect(second.run(2)).to eq("complete")
      expect(signals).to contain_exactly(100, 101, 110, 111)
    end

    it "rechecks the gate identity after acquiring exclusive locks" do
      begin_drain
      file = gate(original.fetch("agent"))
      handoff = controller
      allow(handoff).to receive(:check_source) do
        File.open(file, "r+") do |lock|
          replace_file(file) unless lock.flock(File::LOCK_SH | File::LOCK_NB)
        end
      end
      expect { handoff.run(2) }.to raise_error(error, /identity changed/)
      expect(signals).to be_empty
      expect(record).not_to have_key("stop_requested")
    end

    it "resumes a partial retirement without repeating a signal" do
      handoff = controller
      allow(handoff).to receive(:stop_process) do |worker|
        stop(worker)
        raise error, "controller interrupted"
      end
      expect { handoff.run(2) }.to raise_error(error, /interrupted/)
      expect(controller.run(2)).to eq("complete")
      expect(signals).to eq([ 101, 100 ])
    end

    it "does not signal a still-shutting-down process a second time" do
      handoff = controller
      allow(handoff).to receive(:stop_process) do |worker|
        signals << worker.fetch("pid")
        raise error, "interrupted after TERM"
      end
      expect { handoff.run(2) }.to raise_error(error, /TERM/)
      resumed = controller
      observations = 0
      allow(resumed).to receive(:inspect_process) do |pid|
        observations += 1 if pid == 101
        identities.delete(pid) if pid == 101 && observations >= 2
        identities[pid]
      end
      expect(resumed.run(2)).to eq("complete")
      expect(signals).to eq([ 101, 100 ])
    end

    context "with a changed victim gate" do
      before { replace_poll_gate }

      it "retains ownership and reopens only the verified replacement" do
        before = record
        handoff = controller
        allow(handoff).to receive(:new_requests).and_call_original
        hold { expect(handoff.run(0.2)).to eq("draining") }
        expect(handoff).to have_received(:new_requests).with(:release).once
        expect(record).to include(before.slice("old", "new", "generation"))
        expect(record.fetch("retirement_blocker")).to eq("reason" => "admission_gate_changed", "roles" => [ "poll" ])
        expect_open(replacement)
        original.each_value { |path| expect(read(request(path))).to eq("generation" => before.fetch("generation"), "kind" => "rolling") }
        expect(signals).to be_empty
        hold { expect(controller.run(0.2)).to eq("draining") }
        expect(File).to exist(owner)
      end

      it "clears the retirement blocker when the original gate returns" do
        hold { expect(controller.run(0.2)).to eq("draining") }
        expect(record).to have_key("retirement_blocker")
        file = gate(original.fetch("poll"))
        File.rename("#{file}.held", file)
        begin_drain
        expect(record).not_to have_key("retirement_blocker")
        expect(signals).to be_empty
      end

      it "fences both sides if the original boot changed" do
        mutate(original.fetch("poll")) { |worker| worker["boot_id"] = SecureRandom.uuid }
        expect_deferred(controller, error)
        expect_fenced(replacement)
      end

      it "fences both sides if a shared lease was replaced" do
        replace_file(File.join(pool, "poll-activity-0.lock"))
        expect_deferred(controller, error)
        expect_fenced(replacement)
      end

      it "fences both sides if an original died" do
        identities.delete(100)
        expect_deferred(controller, error)
        expect_fenced(replacement)
      end

      it "fences both sides if the original source changed" do
        handoff = controller
        allow(handoff).to receive(:check_source) do |worker, _|
          raise error, "original source changed" if worker.fetch("workspace") == File.join(pool, "old")
        end
        expect_deferred(handoff, error)
        expect_fenced(replacement)
      end

      it "does not resume serving after retirement began" do
        write(journal, record.merge("phase" => "retiring"))
        expect_deferred(controller, error)
        expect_fenced(replacement)
      end

      it "refuses an unsafe replacement lock" do
        File.chmod(0o644, gate(original.fetch("poll")))
        expect { controller.run(2) }.to raise_error(error, /unsafe/)
        expect_fenced(replacement)
        expect(signals).to be_empty
      end

      it "requires proof of kernel quiescence before retirement" do
        before = record
        expect(controller.run(0.1)).to eq("draining")
        expect(signals).to be_empty
        handoff = controller
        allow(handoff).to receive(:gate_quiescent?).and_return(true)
        expect(handoff.run(2)).to eq("complete")
        expect(record.fetch("old")).to eq(before.fetch("old"))
        expect(record.fetch("gate_recovery")).to include("method" => "linux_fdinfo_flocks")
        expect(signals).to contain_exactly(100, 101)
        expect(File).not_to exist(owner)
      end

      it "keeps verified replacements serving when kernel visibility is unavailable" do
        handoff = controller
        allow(handoff).to receive(:gate_quiescent?).and_raise(error, "kernel lock visibility is unavailable")
        expect(handoff.run(2)).to eq("draining")
        expect(signals).to be_empty
        expect_open(replacement)
        expect(record.fetch("retirement_blocker")).to include("quiescence" => "unavailable")
      end

      it "resumes kernel-proved retirement without repeating a signal" do
        handoff = controller
        allow(handoff).to receive(:gate_quiescent?).and_return(true)
        allow(handoff).to receive(:stop_process) do |worker|
          stop(worker)
          raise error, "controller interrupted"
        end
        expect { handoff.run(2) }.to raise_error(error, /interrupted/)
        resumed = controller
        allow(resumed).to receive(:gate_quiescent?).and_return(true)
        expect(resumed.run(2)).to eq("complete")
        expect(signals).to eq([ 101, 100 ])
      end

      it "rejects a second gate replacement during kernel observation" do
        handoff = controller
        allow(handoff).to receive(:gate_quiescent?) do
          file = gate(original.fetch("poll"))
          File.rename(file, "#{file}.again")
          File.open(file, File::WRONLY | File::CREAT | File::EXCL, 0o600, &:close)
          true
        end
        expect_deferred(handoff, error)
      end

      it "rechecks the original boot after kernel observation" do
        handoff = controller
        allow(handoff).to receive(:gate_quiescent?) do
          mutate(original.fetch("poll")) { |worker| worker["boot_id"] = SecureRandom.uuid }
          true
        end
        expect { handoff.run(2) }.to raise_error(error, /boot metadata/)
        expect(signals).to be_empty
      end
    end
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
