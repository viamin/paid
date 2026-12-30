# frozen_string_literal: true

require "tmpdir"
require_relative "../../bin/lib/rolling_worker_handoff"
require_relative "../../bin/lib/worker_admission_slot_supplier"

module RollingWorkerHelpers
  Admission = Paid::WorkerAdmission
  Handoff = Admission::RollingWorkerHandoff

  def setup_handoff
    @pool = Dir.mktmpdir("rolling")
    @identities = {}
    @signals = []
    @original = publish("old", 100)
    @replacement = publish("new", 110)
  end

  def cleanup_handoff
    FileUtils.remove_entry(@pool)
  end

  attr_reader :pool, :identities, :signals, :original, :replacement

  def journal = File.join(pool, "state/handoff.json")
  def owner = File.join(pool, "rolling-handoff.json")
  def record = read(journal)
  def read(path) = Admission.read_json(path, private_file: true)
  def write(path, value) = Admission.write_json(path, value)
  def request(path) = Admission.request_path(path)
  def gate(path) = Admission.lock_path(path)
  def error = Admission::AdmissionError

  def publish(name, first_pid)
    directory = File.join(pool, name)
    FileUtils.mkdir_p(directory)
    paths = Handoff.readiness_paths(directory)
    paths.each_with_index do |(role, path), index|
      pid = first_pid + index
      profiles = { role => Admission::PROFILE_FIELDS.to_h { |key| [ key, 2 ] } }
      worker = Admission.boot_identity(workspace: directory, revision: "a" * 40, profiles:,
        slot_pool_directory: pool, readiness_file: path, slot_pool_identity: Admission.slot_pool_identity(directory: pool, profiles:),
        deployment_revision: "source-#{name}", service_identity: "b" * 64)
      worker = worker.merge("pid" => pid, "process_start_ticks" => pid)
      identities[pid] = { "start_ticks" => pid, "workspace" => directory }
      write(path, "pid" => pid, "revision" => worker.fetch("revision"), "admission" => worker)
      write(request(path), "kind" => "standby", "boot_id" => worker.fetch("boot_id")) unless name == "old"
    end
    paths
  end

  def controller(old: original, target: replacement, directory: File.dirname(journal), compatible: true)
    handoff = Handoff.new(directory, old, target, compatible_workflows: compatible)
    allow(handoff).to receive(:inspect_process) { |pid| identities[pid] }
    allow(handoff).to receive(:check_source)
    allow(handoff).to receive(:check_cohort)
    allow(handoff).to receive(:gate_quiescent?).and_return(false)
    allow(handoff).to receive(:stop_process) { |worker| stop(worker) }
    handoff
  end

  def stop(worker)
    signals << worker.fetch("pid")
    identities.delete(worker.fetch("pid"))
  end

  def mutate(path)
    marker = read(path)
    yield marker.fetch("admission")
    write(path, marker)
  end

  def hold(paths = original)
    File.open(gate(paths.fetch("agent")), "r+") do |file|
      file.flock(File::LOCK_SH)
      yield
    end
  end

  def begin_drain
    hold { expect(controller.run(0.02)).to eq("draining") }
  end

  def replace_file(path)
    File.rename(path, "#{path}.held")
    File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600, &:close)
  end

  def replace_poll_gate
    begin_drain
    replace_file(gate(original.fetch("poll")))
  end

  def expect_deferred(handoff, reason)
    expect { handoff.run(2) }.to raise_error(reason)
    expect(signals).to be_empty
  end

  def expect_fenced(paths)
    paths.each_value { |path| expect(File).to exist(request(path)) }
  end

  def expect_open(paths)
    paths.each_value { |path| expect(File).not_to exist(request(path)) }
  end
end
