# frozen_string_literal: true

require "rspec"
require_relative "../../../bin/lib/dev_executor_handoff"
require_relative "../../support/maintenance_workers"

# Disposable workers publish real admission markers. The Rails probe is a fixture
# so these cases exercise journal recovery without an operating database or Temporal.
RSpec.describe "Paid self-adoption journal" do # rubocop:disable RSpec/DescribeClass
  include_context "with maintenance workers"

  let(:target) { File.join(root, "accepted") }
  let(:environment) { { "PATH" => "#{target}/bin:#{ENV.fetch('PATH')}" } }
  let(:controller) { Paid::DevExecutorHandoff.new(root, timeout: 1, environment:) }
  let(:preflight) { Paid::DevExecutorPreflight.new(root, transition, environment:) }
  let(:workers) { Paid::WorkerAdmission::RollingWorkerIdentity.snapshot(paths) }
  let(:transition) do
    { "protocol" => 1, "kind" => "accepted-executor", "phase" => "prepared", "generation" => "owned",
      "target" => target, "revision" => revision, "readiness" => File.join(target, "tmp/executor"),
      "verification" => File.join(root, "proof.json"), "primary_signature" => "unchanged",
      "configuration" => {}, "environment" => recorded_environment,
      "managed_generation" => state.slice("target", "source", "new_readiness"), "old" => workers, "primary_processes" => {} }
  end

  before do
    FileUtils.mkdir_p(File.join(target, "bin"))
    write_transition(transition)
    allow(controller).to receive(:primary_signature).and_return("unchanged")
    allow(Paid::DevExecutorPreflight).to receive(:new).and_return(preflight)
    allow(preflight).to receive_messages(validate_target: target, verify_evidence: {})
  end

  def revision = "b" * 40
  def receipt = File.join(directory, "executor-transition.json")
  def write_transition(data) = Paid::WorkerAdmission.write_json(receipt, data)
  def current = Paid::WorkerAdmission.read_json(journal, private_file: true)

  def recorded_environment
    { "PAID_DEVELOPMENT_DATABASE" => "paid_development", "PAID_DEVELOPMENT_CABLE_DATABASE" => "paid_development_cable",
      "PAID_EXECUTOR_REVISION" => revision, "TMPDIR" => File.join(target, "tmp/executor"),
      "PAID_WORKER_SLOT_POOL_DIRECTORY" => File.join(readiness, "pool"), "PAID_DEV_UPDATE_WORKSPACE" => target,
      "PAID_DEV_UPDATE_OVERMIND_SOCKET" => File.join(target, ".overmind.sock"),
      "OVERMIND_SOCKET" => File.join(target, ".overmind.sock"), "SKIP_DEV_CLEANUP" => "1" }
  end

  def probe(response)
    { "git" => 'test "$1" = diff', "bundle" => 'test "$1" = check',
      "rails" => 'test "$1" = runner && test "$PAID_EXECUTOR_REVISION" = "' + revision + '" && touch probe-ran && ' + response }.each do |name, body|
      file = File.join(target, "bin", name)
      File.write(file, "#!/bin/sh\n#{body}\n")
      File.chmod(0o700, file)
    end
  end

  def successful_probe
    result = { "service_identity" => workers.fetch("agent").fetch("service_identity"),
               "deployment_revision" => "development:#{revision}:#{Digest::SHA256.hexdigest('')}",
               "active_runs" => 0, "executing_jobs" => 0, "unknown_jobs" => [] }
    probe("printf '%s\\n' 'executor_preflight:#{JSON.generate(result)}'")
  end

  def expect_preserved_workers
    expect(current.fetch("stop_requested", [])).to be_empty
    expect(requests.none? { |path| File.exist?(path) }).to be(true)
    expect(Paid::WorkerAdmission.read_json(receipt).fetch("old")).to eq(workers)
    workers.each_value do |worker|
      expect(Paid::WorkerAdmission.start_ticks(worker.fetch("pid"))).to eq(worker.fetch("process_start_ticks"))
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016 TEMPORAL-ORCHESTRATION-021
  it "retains a private protocol 1 receipt after the workers disappear" do
    workers.each do |role, worker|
      expect(worker).to include("workspace" => source, "service_identity" => "b" * 64, "deployment_revision" => "fixture")
      expect(worker.fetch("slot_pool")).to include("protocol" => 2, "directory" => File.join(readiness, "pool"))
      expect(worker.fetch("admission_gate")).to include("readiness_file" => paths.fetch(role))
    end
    write_transition(transition.merge("phase" => "stopped"))
    children.each do |child|
      Process.kill("TERM", child.pid)
      child.join(5)
    end
    expect(Paid::WorkerAdmission.read_json(receipt, private_file: true)).to eq(transition.merge("phase" => "stopped"))
    expect(File.stat(receipt).mode & 0o777).to eq(0o600)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "retains the exact maintenance cohort on rejected revalidation and can safely retry" do
    successful_probe
    allow(controller).to receive(:primary_signature).and_return("unchanged", "changed", "unchanged")
    expect { controller.run("drain") }.to raise_error(error, /editing source changed/)
    expect(current).to include("phase" => "maintenance", "maintenance_snapshots" => workers)
    expect(admission).to include("phase" => "aborted", "update_phase" => "draining")
    expect_preserved_workers
    expect(controller.run("drain")).to include("phase" => "stopped")
    expect(admission.fetch("update_phase")).to eq("stopped")
    expect(children.none?(&:alive?)).to be(true)
    expect(Paid::DevWorkerMaintenance.new(root, root, timeout: 2).verify_stopped(current)).to be_truthy
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016 TEMPORAL-ORCHESTRATION-021
  it "defers on a changed process, changed boot or legacy admission protocol before stop intent" do
    successful_probe
    marker = paths.fetch("agent")
    original = Paid::WorkerAdmission.read_json(marker)
    changes = [ [ "process_start_ticks", 1, /worker process identity changed/ ],
                [ "boot_id", SecureRandom.uuid, /original worker instances changed/ ],
                [ "slot_pool", { "protocol" => 1 }, /legacy worker requires a one-time drained upgrade/ ] ]
    changes.each do |field, value, message|
      Paid::WorkerAdmission.write_json(marker, original.merge("admission" => original.fetch("admission").merge(field => value)))
      expect { controller.run("drain") }.to raise_error(error, message)
      expect(current.fetch("phase")).to eq("active")
      expect_preserved_workers
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016 TEMPORAL-ORCHESTRATION-021
  it "preserves the workers when an admission gate stays occupied beyond the budget" do
    successful_probe
    File.open(Paid::WorkerAdmission.lock_path(paths.fetch("agent")), "r+") do |file|
      file.flock(File::LOCK_SH)
      expect { controller.run("drain") }.to raise_error(error, /drain budget/)
    end
    expect(current).to include("phase" => "maintenance", "maintenance_snapshots" => workers)
    expect(admission).to include("phase" => "aborted", "update_phase" => "draining")
    expect_preserved_workers
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "replays the pinned Rails preflight on recovery and defers when the probe fails" do
    successful_probe
    expect(controller.run("recover")).to eq(transition)
    expect(File).to exist(File.join(target, "probe-ran"))
    File.unlink(File.join(target, "probe-ran"))
    probe("exit 1")
    expect { controller.run("recover") }.to raise_error(error, /generation operation failed: rails/)
    expect(File).to exist(File.join(target, "probe-ran"))
    expect(Paid::WorkerAdmission.read_json(receipt)).to eq(transition)
  end
end
