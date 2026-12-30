# frozen_string_literal: true

require_relative "../../support/worker_admission_controller_helpers"

RSpec.describe Paid::WorkerAdmission do # @spec TEMPORAL-ORCHESTRATION-021
  describe Paid::WorkerAdmission::Drain do
    include WorkerAdmissionControllerHelpers

    before { setup_cohort }
    after { cleanup_cohort }

    it "allows a thirty-minute activity within the existing drain budget" do
      controller = drain
      now = 0.0
      allow(controller).to receive(:monotonic) { now }
      allow(controller).to receive(:acquire_locks).and_wrap_original do |method, deadline|
        method.call(deadline)
        now = 1801.0
      end
      expect(controller.acquire(2700)).to include(acknowledged: true)
    end

    it "accepts the same long recovery budget" do
      interrupted
      recovery = drain
      expect(recovery.recover(2700)).to include(acknowledged: true)
      recovery.abort
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "rejects invalid budgets before publishing requests" do
      [ 0, -1, Float::NAN, Float::INFINITY, 3600.01 ].each do |budget|
        expect { drain.acquire(budget) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
        expect(requests.none? { |path| File.exist?(path) }).to be(true)
      end
    end

    it "publishes all requests before waiting for both issued permits" do
      permits = paths.keys.map { |role| reserve(role) }
      controller = drain
      thread = Thread.new { controller.acquire(2) }
      begin
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
        sleep 0.005 until requests.all? { |path| File.exist?(path) } || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        expect(requests.all? { |path| File.exist?(path) }).to be(true)
        expect(thread).to be_alive
        permits.first.close
        expect(thread.join(0.05)).to be_nil
        permits.last.close
        expect(thread.join(1).value).to include(acknowledged: true)
      ensure
        permits.each { |permit| permit.close unless permit.closed? }
        thread.join(2)
      end
    end

    it "aborts only an unchanged pre-stop cohort" do
      controller = acknowledged
      controller.abort
      expect(read_json(controller.journal)["phase"]).to eq("aborted")
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "removes owned requests after a timeout without acknowledging" do
      reserve("poll")
      controller = drain
      expect { controller.acquire(0.05) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(controller.acknowledged).to be(false)
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "rejects legacy readiness and mismatched PID start times before requesting" do
      marker = read_json(paths["agent"])
      write_json(paths["agent"], marker.except("admission"))
      expect { acknowledged }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      write_json(paths["agent"], marker)
      live[11] += 1
      expect { acknowledged }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "coalesces both roles and parent aliases into one lock and request" do
      alias_path = File.join(root, "alias")
      File.symlink(root, alias_path)
      paths["poll"] = File.join(alias_path, "agent")
      expected["poll"] = expected["agent"].dup
      marker("agent", 11, roles: %w[agent poll])
      controller = drain
      expect(controller.acquire(1)).to include(roles: %w[agent poll])
      expect(controller.locks.size).to eq(1)
      expect(controller.requests.size).to eq(1)
    end

    it "preserves a foreign generation and rolls back only its own requests" do
      write_json(requests.last, "generation" => "other")
      expect { acknowledged }.to raise_error(Errno::EEXIST)
      expect(read_json(requests.last)["generation"]).to eq("other")
      expect(File).not_to exist(requests.first)
    end

    it "preserves requests after acknowledgement and requires explicit recovery" do
      interrupted
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
      expect { acknowledged }.to raise_error(Paid::WorkerAdmission::AdmissionError)
    end

    it "requires every new boot at the target revision" do
      controller = acknowledged
      replace("agent", 21)
      replace("poll", 22, revision: WorkerAdmissionControllerHelpers::ORIGINAL)
      expect { controller.resume(WorkerAdmissionControllerHelpers::TARGET, expected) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
      marker("poll", 22, revision: WorkerAdmissionControllerHelpers::TARGET)
      controller.resume(WorkerAdmissionControllerHelpers::TARGET, expected)
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "refuses to abort a changed cohort" do
      controller = acknowledged
      replace("agent", 21)
      expect { controller.abort }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
    end

    it "never follows or deletes a request symlink" do
      target = File.join(root, "target")
      File.write(target, "unchanged")
      File.symlink(target, requests.last)
      expect { acknowledged }.to raise_error(Errno::EEXIST)
      expect(File.symlink?(requests.last)).to be(true)
      expect(File.read(target)).to eq("unchanged")
    end

    it "keeps all lock descriptors close-on-exec" do
      controller = acknowledged
      expect([ controller.controller, *controller.locks ]).to all(be_close_on_exec)
    end

    it "reacquires every lock before acknowledging the unchanged cohort" do
      original = interrupted
      permit = reserve("poll")
      expect { drain.recover(0.05) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
      permit.close
      recovery = drain
      expect(recovery.recover(1)).to include(generation: original.generation, cohort: "unchanged")
      recovery.abort
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "classifies known mixed boots before replacing remaining roles" do
      interrupted
      replace("agent", 21)
      recovery = drain
      expect(recovery.recover(1)).to include(cohort: "mixed", next_action: "finish-target-replacement")
      expect { recovery.resume(WorkerAdmissionControllerHelpers::TARGET, expected) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
      replace("poll", 22)
      recovery.resume(WorkerAdmissionControllerHelpers::TARGET, expected)
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "refuses resume while an original instance remains alive" do
      controller = acknowledged
      replace("agent", 21, retain: true)
      replace("poll", 22)
      expect { controller.resume(WorkerAdmissionControllerHelpers::TARGET, expected) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
    end

    it "refuses target recovery while an original instance remains alive" do
      interrupted
      replace("agent", 21, retain: true)
      replace("poll", 22)
      expect { drain.recover(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
    end

    it "requires original process visibility to resume" do
      controller = acknowledged
      replace_both
      allow(controller).to receive(:original_ticks).and_raise(Errno::EACCES)
      expect { controller.resume(WorkerAdmissionControllerHelpers::TARGET, expected) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
    end

    it "distinguishes a reused PID from the old process" do
      controller = acknowledged
      replace("agent", 21)
      replace("poll", 22)
      live[11] = 999
      controller.resume(WorkerAdmissionControllerHelpers::TARGET, expected)
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "rejects a late successful lock acquisition" do
      controller = drain
      now = 0.0
      allow(controller).to receive(:monotonic) { now }
      allow(controller).to receive(:acquire_locks).and_wrap_original do |method, deadline|
        method.call(deadline)
        now = 2.0
      end
      expect { controller.acquire(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(controller.acknowledged).to be(false)
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "acquires hard-linked gate inodes only once" do
      reserve("agent").close
      File.link(Paid::WorkerAdmission.lock_path(paths["agent"]), Paid::WorkerAdmission.lock_path(paths["poll"]))
      expect(acknowledged.locks.size).to eq(1)
    end

    it "discovers its own link after an interrupted publication" do
      allow(File).to receive(:link).and_wrap_original do |method, *arguments|
        method.call(*arguments)
        raise Paid::WorkerAdmission::AdmissionError, "interrupted"
      end
      expect { acknowledged }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "completes partial pre-ack publication only for unchanged workers" do
      original = interrupted
      write_json(original.journal, read_json(original.journal).merge("phase" => "requested"))
      File.unlink(requests.first)
      recovery = drain
      recovery.recover(1)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
      recovery.abort
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "requires original absence before stopped recovery and keeps all requests" do
      interrupted
      expect { drain(stopped: true).recover(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      live.clear
      recovery = drain(stopped: true)
      expect(recovery.recover(1)).to include(cohort: "stopped", next_action: "setup-and-start-target")
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
      expect { recovery.abort }.to raise_error(Paid::WorkerAdmission::AdmissionError)
    end

    it "resumes and repeats completion from stopped recovery" do
      interrupted
      live.clear
      recovery = drain(stopped: true)
      recovery.recover(1)
      replace_both
      2.times { recovery.resume(WorkerAdmissionControllerHelpers::TARGET, expected) }
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "refuses stopped recovery with unknown process visibility" do
      interrupted
      recovery = drain(stopped: true)
      allow(recovery).to receive(:original_ticks).and_raise(Errno::EACCES)
      expect { recovery.recover(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
    end

    it "enforces monotonic checkpoints and actual exit before stopped" do
      controller = acknowledged
      controller.checkpoint("stopping")
      expect { controller.checkpoint("stopped") }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      live.clear
      controller.checkpoint("stopped")
      controller.checkpoint("setup")
      expect { controller.checkpoint("stopping") }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(read_json(controller.journal)["update_phase"]).to eq("setup")
      controller.close
      expect(drain(stopped: true).recover(1)).to include(update_phase: "setup")
    end

    it "revalidates completed recovery without republishing requests" do
      original = acknowledged
      replace_both
      2.times { original.resume(WorkerAdmissionControllerHelpers::TARGET, expected) }
      recovery = drain
      expect(recovery.recover(1)).to include(completed: true, next_action: "already-complete")
      recovery.resume(WorkerAdmissionControllerHelpers::TARGET, expected)
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
      expect(read_json(original.journal)["phase"]).to eq("resumed")
    end

    it "rejects new requests, changed target revisions and changed boots after completion" do
      controller = acknowledged
      replace_both
      controller.resume(WorkerAdmissionControllerHelpers::TARGET, expected)
      write_json(requests.first, "generation" => SecureRandom.uuid)
      expect { drain.recover(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      File.unlink(requests.first)
      journal = read_json(controller.journal)
      write_json(controller.journal, journal.merge("target_revision" => "c" * 40))
      expect { drain.recover(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      write_json(controller.journal, journal)
      marker("agent", 21, revision: WorkerAdmissionControllerHelpers::TARGET)
      expect { drain.recover(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
    end

    it "fences both-to-split launch paths until verified resume" do
      gates = %w[agent poll both].map { |name| File.join(root, name) }
      split = paths.dup
      paths.transform_values! { gates.last }
      expected.transform_values! { identity(11) }
      marker("agent", 11, roles: %w[agent poll])
      controller = drain(gates: gates)
      controller.acquire(1)
      expect(controller.locks.length).to eq(3)
      gates.each do |path|
        expect(File).to exist(Paid::WorkerAdmission.request_path(path))
        File.open(Paid::WorkerAdmission.lock_path(path), File::RDWR) do |file|
          expect(file.flock(File::LOCK_SH | File::LOCK_NB)).to be(false)
        end
      end
      paths.replace(split)
      replace_both
      controller.resume(WorkerAdmissionControllerHelpers::TARGET, expected, roles: paths)
      expect(gates.none? { |path| File.exist?(Paid::WorkerAdmission.request_path(path)) }).to be(true)
      expect(drain(gates: gates).recover(1)).to include(completed: true)
    end

    it "preserves split-to-both generation and gate coverage during recovery" do
      gates = %w[agent poll both].map { |name| File.join(root, name) }
      original = drain(gates: gates)
      original.acquire(1)
      original.close
      live.replace(23 => 223)
      expected.transform_values! { identity(23) }
      paths.transform_values! { gates.last }
      marker("agent", 23, revision: WorkerAdmissionControllerHelpers::TARGET, roles: %w[agent poll])
      recovery = drain(gates: gates)
      expect(recovery.recover(1)).to include(cohort: "target", generation: original.generation)
      recovery.resume(WorkerAdmissionControllerHelpers::TARGET, expected, roles: paths)
      expect(gates.none? { |path| File.exist?(Paid::WorkerAdmission.request_path(path)) }).to be(true)
    end

    it "cannot abort after the stopping checkpoint" do
      controller = acknowledged
      controller.checkpoint("stopping")
      expect { controller.abort }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
    end

    it "refuses recovery with live originals after recorded stop" do
      original = interrupted
      write_json(original.journal, read_json(original.journal).merge("update_phase" => "stopped"))
      expect { drain.recover(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
    end

    it "refuses a closed owner's abort after another controller takes over" do
      original = interrupted
      recovery = drain
      recovery.recover(1)
      expect { original.abort }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
      recovery.abort
    end

    it "preserves closed admission for malformed snapshots, protocol and phase" do
      original = interrupted
      journal = read_json(original.journal)
      { "snapshots" => {}, "protocol" => 2, "update_phase" => "unknown" }.each do |field, value|
        write_json(original.journal, journal.merge(field => value))
        expect { drain.recover(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
        expect(requests.all? { |path| File.exist?(path) }).to be(true)
      end
    end

    it "recovers an interrupted partial request removal without losing the generation" do
      controller = acknowledged
      replace_both
      allow(File).to receive(:unlink).and_call_original
      allow(File).to receive(:unlink).with(requests.last).and_raise(Errno::EIO)
      expect { controller.resume(WorkerAdmissionControllerHelpers::TARGET, expected) }.to raise_error(Errno::EIO)
      controller.close
      expect(read_json(controller.journal)["phase"]).to eq("resuming")
      expect(requests.count { |path| File.exist?(path) }).to eq(1)
      recovery = drain
      expect(recovery.recover(1)).to include(cohort: "target", generation: controller.generation)
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
      allow(File).to receive(:unlink).and_call_original
      recovery.resume(WorkerAdmissionControllerHelpers::TARGET, expected)
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "recovers a failed final resume record without stopping again" do
      controller = acknowledged
      replace_both
      allow(controller).to receive(:record).and_call_original
      allow(controller).to receive(:record).with("resumed").and_raise(Errno::EIO)
      expect { controller.resume(WorkerAdmissionControllerHelpers::TARGET, expected) }.to raise_error(Errno::EIO)
      controller.close
      expect(read_json(controller.journal)["phase"]).to eq("resuming")
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
      recovery = drain
      expect(recovery.recover(1)).to include(next_action: "verify-and-resume-target")
      expect(requests.all? { |path| File.exist?(path) }).to be(true)
      recovery.resume(WorkerAdmissionControllerHelpers::TARGET, expected)
      expect(read_json(recovery.journal)["phase"]).to eq("resumed")
    end

    it "rejects a genuine worker outside the supervisor cohort" do
      live[13] = 103
      marker("poll", 13)
      expect { acknowledged }.to raise_error(Paid::WorkerAdmission::AdmissionError, /supervisor-owned/)
    end

    it "refuses a replaced PID even when the readiness count is unchanged" do
      live[12] += 1
      expect { acknowledged }.to raise_error(Paid::WorkerAdmission::AdmissionError, /replaced/)
      expect(requests.none? { |path| File.exist?(path) }).to be(true)
    end

    it "coalesces a shared marker without requiring an alias" do
      paths["poll"] = paths["agent"]
      expected["poll"] = expected["agent"]
      marker("agent", 11, roles: %w[agent poll])
      controller = acknowledged
      expect(controller.locks.size).to eq(1)
      expect(controller.requests.size).to eq(1)
    end

    it "rejects changed completed target boots even with unchanged process identities" do
      original = acknowledged
      replace_both
      original.resume(WorkerAdmissionControllerHelpers::TARGET, expected)
      marker("agent", 21, revision: WorkerAdmissionControllerHelpers::TARGET)
      expect { drain.recover(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /completed target boot/)
    end

    def start_worker
      directory = File.join(root, "bin")
      FileUtils.mkdir_p(directory)
      File.write(File.join(directory, "temporal_worker"), "$stdout.sync = true\nputs Process.pid\nsleep 30\n")
      reader, writer = IO.pipe
      pid = Process.spawn(child_environment, RbConfig.ruby, "bin/temporal_worker", chdir: root, out: writer)
      workers << pid
      writer.close
      expect(IO.select([ reader ], nil, nil, 2)).not_to be_nil
      expect(Integer(reader.gets)).to eq(pid)
      live[pid] = Paid::WorkerAdmission.process_identity(pid).fetch("start_ticks")
      pid
    ensure
      reader&.close
      writer&.close unless writer&.closed?
    end

    context "with real process identities and controller pipes" do
      let(:workers) { [] }
      let(:child_environment) { { "RUBYOPT" => nil, "RUBYLIB" => nil } }

      after do
        workers.each do |pid|
          Process.kill("TERM", pid)
          Process.wait(pid)
        rescue Errno::ESRCH, Errno::ECHILD
          next
        end
      end

      def recover_through_pipe
        Open3.popen2e(child_environment, *command, "--mode", "recover", "--finish-handshake") do |input, reader, child|
          expect(IO.select([ reader ], nil, nil, 3)).not_to be_nil
          expect(JSON.parse(reader.gets)).to include("status" => "acknowledged")
          input.puts("abort")
          expect(JSON.parse(reader.gets)).to include("status" => "aborted")
          expect(child).to be_alive
          expect(requests.none? { |path| File.exist?(path) }).to be(true)
          input.puts("close")
          expect(child.join(2).value).to be_success
        end
      end

      it "preserves an acknowledged generation on EOF and supports explicit recovery" do
        paths.each_key do |role|
          pid = start_worker
          expected[role] = identity(pid)
          marker(role, pid)
        end
        output, status = Open3.capture2e(child_environment, *command)
        messages = output.lines.map { |line| JSON.parse(line) }
        expect(status.exitstatus).to eq(1)
        expect(messages.first).to include("status" => "acknowledged")
        expect(messages.last).to include("status" => "deferred", "recovery_required" => true)
        expect(requests.all? { |path| File.exist?(path) }).to be(true)
        recover_through_pipe
      end

      def observe_orphaned_controller
        # The test process retains the pipe writer after the launching child exits.
        reader, writer = IO.pipe
        output, controller_output = IO.pipe
        release, signal = IO.pipe
        launcher = fork do
          writer.close
          output.close
          signal.close
          Process.spawn(child_environment, *command, in: reader, out: controller_output, err: controller_output)
          release.read(1)
          exit! 0
        end
        reader.close
        release.close
        controller_output.close
        expect(IO.select([ output ], nil, nil, 3)).not_to be_nil
        expect(JSON.parse(output.gets)).to include("status" => "acknowledged")
        signal.close
        Process.wait(launcher)
        expect(IO.select([ output ], nil, nil, 3)).not_to be_nil
        JSON.parse(output.gets)
      ensure
        [ reader, writer, output, controller_output, release, signal ].compact.each { |io| io.close unless io.closed? }
      end

      it "detects caller exit even while another process keeps stdin open" do
        pid = start_worker
        paths["poll"] = paths["agent"]
        expected.transform_values! { identity(pid) }
        marker("agent", pid, roles: %w[agent poll])
        deferred = observe_orphaned_controller
        expect(deferred).to include("status" => "deferred", "recovery_required" => true)
        expect(deferred.fetch("reason")).to include("caller exited")
        recovery = drain
        recovery.recover(1)
        recovery.abort
        expect(requests.none? { |path| File.exist?(path) }).to be(true)
      end
    end
  end

  describe ".supervisor_cohort" do
    include WorkerAdmissionControllerHelpers

    let(:workspace) { "/private/workspace" }
    let(:supervisors) { { "poll" => { "pid" => 10, "start_ticks" => 100 }, "agent" => { "pid" => 20, "start_ticks" => 200 } } }
    let(:processes) do
      {
        10 => { "parent" => 1, "start_ticks" => 100 },
        11 => { "parent" => 10, "start_ticks" => 101 },
        12 => { "parent" => 11, "start_ticks" => 102, "workspace" => workspace, "worker_roles" => [ "poll" ] },
        20 => { "parent" => 1, "start_ticks" => 200 },
        21 => { "parent" => 20, "start_ticks" => 201, "workspace" => workspace, "worker_roles" => [ "agent" ] }
      }
    end

    def cohort = described_class.supervisor_cohort(workspace, supervisors, processes)

    it "resolves workers through wrapper descendants" do
      expect(cohort).to eq("poll" => { "pid" => 12, "start_ticks" => 102 }, "agent" => { "pid" => 21, "start_ticks" => 201 })
    end

    it "rejects a same-workspace orphan outside the supervisor" do
      processes[30] = processes[12].merge("parent" => 1)
      expect { cohort }.to raise_error(Paid::WorkerAdmission::AdmissionError)
    end

    it "rejects PID reuse, a missing role or duplicate workers" do
      original = processes.dup
      processes[10] = processes[10].merge("start_ticks" => 999)
      expect { cohort }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      processes.replace(original)
      processes.delete(12)
      expect { cohort }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      processes.replace(original)
      processes[13] = processes[12].dup
      expect { cohort }.to raise_error(Paid::WorkerAdmission::AdmissionError)
    end

    it "covers both roles in one supervised process" do
      supervisors["agent"] = supervisors["poll"]
      processes.delete(21)
      processes[12]["worker_roles"] = %w[agent poll]
      expect(cohort).to eq(%w[agent poll].to_h { |role| [ role, { "pid" => 12, "start_ticks" => 102 } ] })
    end

    it "rejects wrong mode and cross-workspace descendants" do
      original = processes[12]
      [ { "worker_roles" => [ "agent" ] }, { "workspace" => "/elsewhere" } ].each do |change|
        processes[12] = original.merge(change)
        expect { cohort }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      end
    end
  end
end
