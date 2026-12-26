# frozen_string_literal: true

require_relative "../../support/worker_admission_controller_helpers"

RSpec.describe Paid::WorkerAdmission do # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
  include WorkerAdmissionControllerHelpers

  let(:journal) { File.join(root, "tmp/worker-admission.json") }
  let(:original_bytes) { File.binread(journal) }
  let(:record) { JSON.parse(original_bytes) }

  before do
    setup_cohort
    original = acknowledged
    live.clear
    original.checkpoint("stopped")
    original.close
    requests.each { |path| File.unlink(path) }
    original_bytes
    replace_both
  end

  after { cleanup_cohort }

  def expect_unchanged
    expect(File.binread(journal)).to eq(original_bytes)
    expect(requests.none? { |path| File.exist?(path) }).to be(true)
  end

  it "archives the historical record and requires a new drain" do
    controller = drain
    result = controller.retire(1)
    expect(result).to include(status: "retired", current_quiescence_acknowledged: false)
    expect(File.binread(result.fetch(:archive))).to eq(original_bytes)
    expect(controller.acknowledged).to be(false)
    expect(read_json(journal)["phase"]).to eq("retired")
    expect { controller.resume(WorkerAdmissionControllerHelpers::TARGET, expected) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
    acknowledged.abort
  end

  it "neither waits for nor releases current busy reservations" do
    reserve("agent")
    drain.retire(0.1)
    File.open(described_class.lock_path(paths["agent"]), File::RDWR) do |file|
      expect(file.flock(File::LOCK_EX | File::LOCK_NB)).to be(false)
    end
  end

  it "refuses live or unknown originals without mutation" do
    live[11] = 101
    expect { drain.retire(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
    live.delete(11)
    controller = drain
    allow(controller).to receive(:original_ticks).and_raise(Errno::EACCES)
    expect { controller.retire(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
    expect_unchanged
  end

  it "preserves every existing request regardless of its owner" do
    [ record["generation"], SecureRandom.uuid ].each do |generation|
      write_json(requests.last, "generation" => generation, "workspace" => root)
      contents = File.binread(requests.last)
      expect { drain.retire(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(File.binread(requests.last)).to eq(contents)
      File.unlink(requests.last)
      expect_unchanged
    end
  end

  it "refuses a competing controller" do
    drain.serialize
    expect { drain.retire(1) }.to raise_error(Errno::EWOULDBLOCK)
    expect_unchanged
  end

  it "refuses a changed current cohort" do
    controller = drain
    calls = 0
    allow(controller).to receive(:snapshot).and_wrap_original do |method, role|
      calls += 1
      marker(role, expected[role]["pid"]) if calls == 3
      method.call(role)
    end
    expect { controller.retire(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
    expect_unchanged
  end

  it "refuses invalid budgets before mutation" do
    [ 0, -1, 121, Float::NAN ].each do |budget|
      expect { drain.retire(budget) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect_unchanged
    end
  end

  it "refuses malformed or incomplete records without replacement" do
    { "protocol" => true, "workspace" => "/elsewhere", "target_revision" => "c" * 40,
      "phase" => "requested", "update_phase" => "starting", "generation" => "../foreign",
      "snapshots" => {}, "expected_processes" => {}, "target_roles" => { "agent" => "replacement" } }.each do |field, value|
      write_json(journal, record.merge(field => value))
      before = File.binread(journal)
      expect { drain.retire(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect(File.binread(journal)).to eq(before)
    end
  end

  it "refuses expired observation" do
    controller = drain
    allow(controller).to receive(:check_deadline).and_raise(Paid::WorkerAdmission::AdmissionError, "expired")
    expect { controller.retire(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
    expect_unchanged
  end

  it "preserves the original on write interruption and permits retry" do
    controller = drain
    allow(described_class).to receive(:write_json).and_raise(Errno::EIO)
    expect { controller.retire(1) }.to raise_error(Errno::EIO)
    expect_unchanged
    allow(described_class).to receive(:write_json).and_call_original
    expect(File.binread(drain.retire(1).fetch(:archive))).to eq(original_bytes)
  end

  it "never overwrites a colliding archive" do
    archive = File.join(root, "tmp", "worker-admission-retired-#{record.fetch('generation')}.json")
    write_json(archive, "foreign" => true)
    before = File.binread(archive)
    expect { drain.retire(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
    expect(File.binread(archive)).to eq(before)
    expect_unchanged
  end

  it "preserves a request appearing after archival" do
    allow(File).to receive(:link).and_wrap_original do |method, *arguments|
      method.call(*arguments)
      write_json(requests.first, "generation" => "foreign", "workspace" => root)
    end
    expect { drain.retire(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
    expect(File.binread(journal)).to eq(original_bytes)
    expect(read_json(requests.first)["generation"]).to eq("foreign")
  end

  it "reports retirement without an admission handshake" do
    controller = drain
    allow(Paid::WorkerAdmission::Drain).to receive(:new).and_return(controller)
    output = StringIO.new
    expect(Paid::WorkerAdmission::Controller.run(command.drop(2) + %w[--mode retire], output: output)).to eq(0)
    expect(JSON.parse(output.string)).to include("status" => "retired")
  end

  it "requires a verified current boot and source identity" do
    { "boot_id" => record["snapshots"]["agent"]["boot_id"], "workspace" => "/elsewhere",
      "process_start_ticks" => 999, "profiles" => {} }.each do |field, value|
      marker("agent", 21)
      current = read_json(paths["agent"])
      current["admission"][field] = value
      write_json(paths["agent"], current)
      expect { drain.retire(1) }.to raise_error(Paid::WorkerAdmission::AdmissionError)
      expect_unchanged
    end
  end
end
