# frozen_string_literal: true

require "tmpdir"
require_relative "../../bin/lib/worker_admission_slot_supplier"

RSpec.shared_context "with maintenance workers" do
  let(:root) { Dir.mktmpdir("maintenance") }
  let(:directory) { File.join(root, "tmp/dev-worker-generations") }
  let(:source) { File.join(directory, "fixture/source") }
  let(:readiness) { File.dirname(source) }
  let(:paths) { Paid::WorkerAdmission::RollingWorkerHandoff.readiness_paths(readiness) }
  let(:state) { { "phase" => "active", "target" => "a" * 40, "source" => source, "new_readiness" => readiness } }
  let(:error) { Paid::WorkerAdmission::AdmissionError }
  let(:children) { [] }

  before do
    FileUtils.mkdir_p(File.join(source, "bin"), mode: 0o700)
    File.write(File.join(source, "bin/temporal_worker"), "$stdout.sync = true\nputs Process.pid\nsleep 300\n")
    paths.each { |role, path| start_worker(role, path) }
    Paid::WorkerAdmission.write_json(journal, state)
  end

  after do
    children.each do |child|
      Process.kill("TERM", child.pid) if child.alive?
      child.join(5)
    rescue Errno::ESRCH
      next
    end
    FileUtils.remove_entry(root)
  end

  def journal = File.join(directory, "current.json")
  def admission = Paid::WorkerAdmission.read_json(File.join(source, "tmp/worker-admission.json"))
  def requests = paths.values.map { |path| Paid::WorkerAdmission.request_path(path) }

  def start_worker(role, path)
    # The command line alone can become visible before Ruby has finished booting.
    pid = IO.pipe do |reader, writer|
      child = Process.spawn({ "RUBYOPT" => nil, "RUBYLIB" => nil, "TEMPORAL_WORKER_MODE" => role },
        RbConfig.ruby, "bin/temporal_worker", "--mode=#{role}", chdir: source, out: writer, err: File::NULL)
      children << Process.detach(child)
      writer.close
      raise "fixture worker not ready" unless IO.select([ reader ], nil, nil, 5) && Integer(reader.gets) == child

      child
    end
    profiles = { role => Paid::WorkerAdmission::PROFILE_FIELDS.to_h { |name| [ name, 2 ] } }
    pool = File.join(readiness, "pool")
    identity = Paid::WorkerAdmission.boot_identity(workspace: source, revision: state.fetch("target"), profiles:,
      slot_pool_directory: pool, readiness_file: path, slot_pool_identity: Paid::WorkerAdmission.slot_pool_identity(directory: pool, profiles:),
      deployment_revision: "fixture", service_identity: "b" * 64)
    identity = identity.merge("pid" => pid, "process_start_ticks" => Paid::WorkerAdmission.start_ticks(pid))
    Paid::WorkerAdmission.write_json(path, { "pid" => pid, "revision" => state.fetch("target"), "admission" => identity })
  end
end
