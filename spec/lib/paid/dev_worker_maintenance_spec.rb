# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../bin/lib/dev_worker_maintenance"
require_relative "../../support/maintenance_workers"

RSpec.describe Paid::DevWorkerMaintenance do
  include_context "with maintenance workers"

  let(:manager) { described_class.new(root, root, timeout: 2) }

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008 DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "holds both admission gates through revalidation and records intent before retiring exact workers" do
    expect(manager).to receive(:stop_process).twice.and_wrap_original do |method, worker|
      recorded = JSON.parse(File.read(journal))
      expect(recorded.fetch("stop_requested")).to include("#{worker.fetch("pid")}:#{worker.fetch("process_start_ticks")}")
      expect(admission.fetch("update_phase")).to eq("stopping")
      method.call(worker)
    end
    result = manager.drain(state) do
      expect(admission.fetch("phase")).to eq("acknowledged")
      paths.each_value do |path|
        File.open(Paid::WorkerAdmission.lock_path(path), "r+") do |file|
          expect(file.flock(File::LOCK_SH | File::LOCK_NB)).to be(false)
        end
      end
    end
    expect(result).to eq(4)
    expect(admission.fetch("update_phase")).to eq("stopped")
    expect(JSON.parse(File.read(journal)).fetch("phase")).to eq("stopped")
    expect(children.none?(&:alive?)).to be(true)
    expect { manager.verify_stopped(state) }.not_to raise_error
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "aborts on rejected executor revalidation without signalling either original" do
    expect(manager).not_to receive(:stop_process)
    expect { manager.drain(state) { raise error, "source changed" } }.to raise_error(error, /source changed/)
    expect(admission.fetch("phase")).to eq("aborted")
    expect(requests.none? { |path| File.exist?(path) }).to be(true)
    expect(state.fetch("phase")).to eq("maintenance")
    expect(state.fetch("stop_requested")).to be_empty
    expect(state.fetch("maintenance_snapshots")).to eq(admission.fetch("snapshots"))
    expect(children.all?(&:alive?)).to be(true)
    start_worker("poll", paths.fetch("poll"))
    expect { manager.drain(state) }.to raise_error(error, /instances changed|uncovered/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "waits for the exact process record to disappear before recording a stop" do
    # Simulate one observation before the dead worker has been reaped.
    first = true
    allow(manager).to receive(:original_present?).and_wrap_original do |method, worker|
      next method.call(worker) unless first

      first = false
      true
    end
    expect(manager).to receive(:sleep).with(0.05).at_least(:once).and_call_original
    expect(manager.drain(state)).to eq(4)
    expect(admission.fetch("update_phase")).to eq("stopped")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "never repeats a signal after an interrupted stop and waits for the original instances" do
    expect(manager).to receive(:stop_process).once.and_raise(error, "interrupted")
    expect { manager.drain(state) }.to raise_error(error, /interrupted/)
    recorded = JSON.parse(File.read(journal))
    expect(recorded.fetch("stop_requested").size).to eq(1)
    expect(manager.drain(recorded)).to eq(2)
    expect(recorded.fetch("phase")).to eq("maintenance")
    expect(children.all?(&:alive?)).to be(true)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "waits for exclusive admission before issuing any stop" do
    File.open(Paid::WorkerAdmission.lock_path(paths.fetch("agent")), "r+") do |file|
      file.flock(File::LOCK_SH)
      short = described_class.new(root, root, timeout: 0.1)
      expect { short.drain(state) }.to raise_error(error, /drain budget/)
    end
    expect(state.fetch("stop_requested")).to be_empty
    expect(children.all?(&:alive?)).to be(true)
    expect(requests.none? { |path| File.exist?(path) }).to be(true)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "preserves pending ownership if the recorded acknowledgement is missing" do
    allow(manager).to receive(:stop_process).and_raise(error, "interrupted")
    expect { manager.drain(state) }.to raise_error(error, /interrupted/)
    File.unlink(File.join(source, "tmp/worker-admission.json"))
    expect { manager.drain(state) }.to raise_error(error, /acknowledgement/)
    expect(state.fetch("phase")).to eq("maintenance")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "does not accept a stopped receipt while an original is live" do
    expect { manager.drain(state) { raise error, "source changed" } }.to raise_error(error, /source changed/)
    state["phase"] = "stopped"
    expect { manager.verify_stopped(state) }.to raise_error(error, /remains alive/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "keeps the stopped receipt until fresh primary workers match the current revision" do
    expect(manager.drain(state)).to eq(4)
    current = state.fetch("maintenance_snapshots").transform_values do |worker|
      worker.merge("workspace" => root, "revision" => "d" * 40, "boot_id" => SecureRandom.uuid)
    end
    allow(manager).to receive_messages(git: "c" * 40, snapshot: current)
    expect { manager.finish_drained(state) }.to raise_error(error, /primary cohort/)
    expect(File).to exist(journal)
    current.each_value { |worker| worker["revision"] = "c" * 40 }
    expect(manager.finish_drained(state)).to eq(0)
    expect(File).not_to exist(journal)
    archive = Dir.glob(File.join(directory, "maintenance-*.json")).fetch(0)
    expect(JSON.parse(File.read(archive))).to eq(state)
  end
end
