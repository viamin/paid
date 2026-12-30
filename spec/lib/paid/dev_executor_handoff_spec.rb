# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../bin/lib/dev_executor_handoff"

RSpec.describe Paid::DevExecutorHandoff do
  let(:root) { Dir.mktmpdir("executor") }
  let(:controller) { described_class.new(root, environment:) }
  let(:supervisor) { instance_double(Paid::DevExecutorSupervisor) }
  let(:maintenance) { instance_double(Paid::DevWorkerMaintenance) }
  let(:preflight) { instance_double(Paid::DevExecutorPreflight) }
  let(:managed) { { "generation" => "original", "source" => File.join(root, "source"), "target" => "a" * 40, "new_readiness" => pool } }
  let(:old) { { "agent" => { "pid" => 101, "process_start_ticks" => 201, "slot_pool" => { "directory" => pool } },
                "poll" => { "pid" => 102, "process_start_ticks" => 202 } } }
  let(:state) do
    { "protocol" => 1, "kind" => "accepted-executor", "phase" => "prepared", "generation" => "owned",
      "target" => target, "revision" => revision, "readiness" => readiness, "verification" => proof,
      "primary_signature" => signature, "configuration" => {}, "managed_generation" => managed,
      "old" => old, "primary_processes" => {}, "environment" => recorded_environment }
  end
  let(:actual) { { "workers" => { "agent" => { "boot_id" => "new-agent" }, "poll" => { "boot_id" => "new-poll" } } } }

  def target = File.join(root, "accepted")
  def directory = File.join(root, "tmp/dev-worker-generations")
  def journal = File.join(directory, "executor-transition.json")
  def current = File.join(directory, "current.json")
  def pool = File.join(root, "pool")
  def readiness = File.join(target, "tmp/executor")
  def proof = File.join(root, "proof.json")
  def revision = "b" * 40
  def signature = "a" * 64
  def environment = { "PAID_DEVELOPMENT_DATABASE" => "dev", "PAID_DEVELOPMENT_CABLE_DATABASE" => "cable", "GIT_DIR" => "/wrong" }

  def recorded_environment
    environment.except("GIT_DIR").merge("PAID_EXECUTOR_REVISION" => revision, "TMPDIR" => readiness,
      "PAID_WORKER_SLOT_POOL_DIRECTORY" => pool, "PAID_DEV_UPDATE_WORKSPACE" => target,
      "PAID_DEV_UPDATE_OVERMIND_SOCKET" => File.join(target, ".overmind.sock"),
      "OVERMIND_SOCKET" => File.join(target, ".overmind.sock"), "SKIP_DEV_CLEANUP" => "1")
  end
  def requests = [ "", "-both", "-agent", "-poll" ].map { |suffix| File.join(readiness, "paid-worker-ready-temporal_worker#{suffix}.admission.request") }
  def owner = File.join(pool, "rolling-handoff.json")
  def archive = File.join(directory, "retired-executor-owned.json")
  def error = Paid::WorkerAdmission::AdmissionError

  before do
    FileUtils.mkdir_p([ directory, pool, readiness ], mode: 0o700)
    write(current, managed.merge("phase" => "active", "local_snapshot" => true))
    allow(Paid::DevExecutorSupervisor).to receive(:new).and_return(supervisor)
    allow(Paid::DevWorkerMaintenance).to receive(:new).and_return(maintenance)
    allow(Paid::DevExecutorPreflight).to receive(:new).and_return(preflight)
    allow(preflight).to receive_messages(validate_target: target, verify_evidence: {}, verify_configuration: true,
      verify_shared_dependencies: true, preflight: {}, verify_signing: true)
    allow(supervisor).to receive_messages(operating_snapshot: [ old, {} ], runtime_present?: false, verify_absence: true,
      verify_target: actual)
    allow(controller).to receive_messages(primary_signature: signature, snapshot: old)
  end

  after { FileUtils.remove_entry(root) }

  def write(path, data) = Paid::WorkerAdmission.write_json(path, data)
  def read(path) = Paid::WorkerAdmission.read_json(path, private_file: true)

  def prepare
    controller.run("prepare", target:, revision:, readiness:, verification: proof)
  end

  def record(phase)
    write(journal, state.merge("phase" => phase))
    write(current, managed.merge("phase" => "stopped", "maintenance_snapshots" => old)) if %w[stopped launching verified].include?(phase)
  end

  def procfile
    File.write(File.join(target, "Procfile.dev"), "web: bin/dev-web\njobs: bin/dev-good-job-worker\nworker_poll: bin/dev-temporal-worker\nworker_agent: bin/dev-temporal-worker\n")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "binds a target and private fences without changing the editing checkout" do
    File.write(File.join(root, "preview.rb"), "preview bytes")
    File.write(File.join(root, ".env"), "TEST_ONLY=dummy")
    original = read(current)
    result = prepare
    expect(result).to include("phase" => "prepared", "revision" => revision, "target" => target)
    expect(read(journal)).to eq(result)
    expect(read(current)).to eq(original)
    expect(File.read(File.join(root, "preview.rb"))).to eq("preview bytes")
    expect(File.realpath(File.join(target, ".env"))).to eq(File.join(root, ".env"))
    expect(result.fetch("environment")).to include("PAID_EXECUTOR_REVISION" => revision, "TMPDIR" => readiness)
    expect(read(owner)).to eq("journal" => journal, "generation" => result.fetch("generation"))
    requests.each { |file| expect(read(file)).to eq("generation" => result.fetch("generation"), "kind" => "rolling") }
    expect { prepare }.to raise_error(error, /already owns/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
  it "refuses unverified evidence and foreign fences before claiming the workspace" do
    allow(preflight).to receive(:verify_evidence).and_raise(error, "main verification unavailable")
    expect { prepare }.to raise_error(error, /main verification/)
    expect(File).not_to exist(journal)
    allow(preflight).to receive(:verify_evidence).and_return({})
    write(requests.last, "generation" => "foreign")
    expect { prepare }.to raise_error(error, /another controller/)
    expect(File).not_to exist(journal)
    expect(File).not_to exist(owner)
    expect(read(requests.last)).to eq("generation" => "foreign")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "recovers an interrupted reservation and only releases the recorded owner's requests" do
    record("preparing")
    expect(controller.run("recover")).to include("phase" => "prepared")
    write(journal, state.merge("phase" => "preparing"))
    expect(controller.run("recover")).to include("phase" => "prepared")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "only releases requests owned by the recorded transition" do
    record("preparing")
    controller.run("recover")
    write(owner, "generation" => "foreign", "journal" => journal)
    expect { controller.run("abort") }.to raise_error(error, /another handoff/)
    expect(requests).to all(satisfy { |path| File.exist?(path) })
    write(owner, "generation" => "owned", "journal" => journal)
    write(requests.last, "generation" => "foreign")
    expect { controller.run("abort") }.to raise_error(error, /another controller/)
    expect(requests).to all(satisfy { |path| File.exist?(path) })
    write(requests.last, "generation" => "owned", "kind" => "rolling")
    expect(controller.run("abort")).to include("phase" => "aborted")
    expect(requests).to all(satisfy { |path| !File.exist?(path) })
    expect(File).not_to exist(owner)
    expect(File).not_to exist(journal)
    expect(read(File.join(directory, "executor-aborted-owned.json"))).to include("phase" => "aborted")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "rejects a foreign managed generation and a drain with outstanding requests or stop intent" do
    record("prepared")
    write(current, managed.merge("generation" => "foreign", "phase" => "active"))
    expect { controller.run("abort") }.to raise_error(error, /pre-stop transition/)
    source = managed.fetch("source")
    FileUtils.mkdir_p(File.join(source, "tmp"))
    write(current, managed.merge("phase" => "maintenance"))
    receipt = File.join(source, "tmp/worker-admission.json")
    aborted = { "workspace" => source, "target_revision" => managed.fetch("target"), "phase" => "aborted", "update_phase" => "draining" }
    write(receipt, aborted)
    request = File.join(pool, "paid-worker-ready-temporal_worker-poll.admission.request")
    write(request, "generation" => "foreign")
    expect { controller.run("abort") }.to raise_error(error, /safely aborted/)
    expect(File).to exist(request)
    File.unlink(request)
    write(receipt, aborted.merge("update_phase" => "stopping"))
    expect { controller.run("abort") }.to raise_error(error, /safely aborted/)
    write(receipt, aborted)
    controller.run("abort")
    expect(read(current)).to include("phase" => "active")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "rechecks the source after acknowledgement and only records a verified stop" do
    record("prepared")
    expect(Paid::DevWorkerMaintenance).to have_received(:new).with(root, anything, timeout: 120)
    allow(maintenance).to receive(:drain).and_return(2)
    expect(controller.run("drain")).to include("phase" => "prepared", "revision" => revision)
    expect(preflight).to receive(:preflight).with(idle: true).ordered
    expect(maintenance).to receive(:drain).ordered.and_yield.and_return(4)
    expect(preflight).to receive(:preflight).with(idle: true).ordered
    expect(controller.run("drain")).to include("phase" => "stopped")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "refuses a restarted original before asking maintenance to stop it" do
    record("prepared")
    allow(controller).to receive(:snapshot).and_return({})
    expect(maintenance).not_to receive(:drain)
    expect { controller.run("drain") }.to raise_error(error, /instances changed/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "returns the same detached plan with pinned roles, private readiness and explicit root" do
    record("stopped")
    procfile
    plan = controller.run("launch-plan")
    expect(controller.run("launch-plan")).to eq(plan)
    file = File.join(readiness, "Procfile")
    expect(plan).to include("argv" => [ "bin/dev", "--detach", "-f", file, "--root", target ], "cwd" => target)
    expect(plan.fetch("unset")).to include(*%w[BUNDLE_GEMFILE BUNDLE_BIN_PATH RUBYOPT RUBYLIB PORT TMUX GIT_DIR
                                                TEMPORAL_WORKER_MODE PAID_MANAGED_WORKERS_STOPPED DEV_DETACHED])
    expect(File.stat(file).mode & 0o777).to eq(0o600)
    expect(File.read(file)).to include("WORKER_READINESS_FILE=#{readiness}/paid-worker-ready-jobs", "PAID_EXECUTOR_REVISION=#{revision}")
    expect(File.read(file)).not_to include("PAID_WORKER_STANDBY")
    expect(read(journal)).to include("phase" => "launching", "launch_plan" => plan)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "retries the exact Python protocol 1 Procfile with a spaced path and rejects edits" do
    allow(self).to receive(:target).and_return(File.join(root, "paid worktree"))
    FileUtils.mkdir_p(readiness, mode: 0o700)
    record("stopped")
    procfile
    plan = controller.run("launch-plan")
    file = File.join(readiness, "Procfile")
    legacy = File.read(file).gsub(/=([^ ]+\\ [^ ]+)/) { "='#{Regexp.last_match(1).delete('\\')}'" }
    expect(legacy).to include("TMPDIR='#{readiness}'")
    File.write(file, legacy)

    expect(controller.run("launch-plan")).to eq(plan)
    expect(File.read(file)).to eq(legacy)
    File.write(file, legacy.sub("bin/dev-web", "bin/dev-web --changed"))
    expect { controller.run("launch-plan") }.to raise_error(error, /definition changed/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "rejects injected or redirected launch settings before invoking the target probe" do
    record("stopped")
    expect(preflight).not_to receive(:preflight)
    [ { "RUBYOPT" => "foreign" }, { "TMPDIR" => root }, { "PAID_EXECUTOR_REVISION" => "f" * 40 } ].each do |change|
      write(journal, read(journal).merge("environment" => recorded_environment.merge(change)))
      expect { controller.run("launch-plan") }.to raise_error(error, /environment changed/)
    end
    expect(File).not_to exist(File.join(readiness, "Procfile"))
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "refuses live originals, uncertain bootstraps, symlinks and missing or duplicate roles" do
    record("stopped")
    procfile
    allow(supervisor).to receive(:verify_absence).and_raise(error, "old web remains alive")
    expect { controller.run("launch-plan") }.to raise_error(error, /old web/)
    allow(supervisor).to receive(:verify_absence).and_return(true)
    allow(supervisor).to receive(:runtime_present?).and_return(true, false)
    expect { controller.run("launch-plan") }.to raise_error(error, /already present/)
    file = File.join(readiness, "Procfile")
    File.symlink(proof, file)
    expect { controller.run("launch-plan") }.to raise_error(error, /definition changed/)
    File.unlink(file)
    File.write(File.join(target, "Procfile.dev"), "web: bin/dev-web\n")
    expect { controller.run("launch-plan") }.to raise_error(error, /missing or duplicate/)
    expect(read(journal)).to include("phase" => "stopped")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
  it "recovers without launching again, retains fences on failure, and archives only after verification" do
    record("preparing")
    controller.run("recover")
    record("stopped")
    procfile
    controller.run("launch-plan")
    allow(supervisor).to receive(:verify_target).and_raise(error, "target boot unavailable")
    expect { controller.run("recover") }.to raise_error(error, /boot unavailable/)
    expect(read(journal)).to include("phase" => "launching")
    expect(requests).to all(satisfy { |path| File.exist?(path) })
    allow(supervisor).to receive(:verify_target).and_return(actual)
    allow(controller).to receive(:release).and_wrap_original do |method|
      expect(read(journal)).to include("phase" => "verified", "target_observation" => actual)
      expect(read(archive)).to include("phase" => "stopped", "maintenance_snapshots" => old)
      method.call
    end
    result = controller.run("recover")
    expect(result).to include("phase" => "complete", "target_observation" => actual)
    expect(read(current)).to include("phase" => "retired_executor", "executor_transition" => journal)
    expect(File).not_to exist(owner)
    expect(requests).to all(satisfy { |path| !File.exist?(path) })
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
  it "reads a completed receipt without reopening or archiving the generation" do
    record("complete")
    File.unlink(current)
    expect(supervisor).not_to receive(:verify_target)
    expect(controller.run("finish")).to eq(read(journal))
    expect(File).not_to exist(archive)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
  it "keeps target admission fenced when a conflicting retirement archive already exists" do
    record("preparing")
    controller.run("recover")
    record("launching")
    write(archive, read(current).merge("generation" => "foreign"))
    expect { controller.run("finish") }.to raise_error(error, /retired generation evidence changed/)
    expect(requests).to all(satisfy { |file| File.exist?(file) })
    expect(File).to exist(owner)
    expect(read(journal)).to include("phase" => "launching")
    expect(read(current)).to include("phase" => "stopped")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
  it "refuses a replacement boot or a foreign archive during partial recovery" do
    record("verified")
    write(journal, read(journal).merge("target_observation" => { "workers" => "first" }))
    expect { controller.run("recover") }.to raise_error(error, /target instances changed/)
    write(journal, read(journal).merge("target_observation" => actual))
    write(archive, read(current).merge("generation" => "foreign"))
    File.unlink(current)
    expect { controller.run("recover") }.to raise_error(error, /retirement/)
    write(archive, managed.merge("phase" => "stopped", "maintenance_snapshots" => old))
    expect(controller.run("recover")).to include("phase" => "complete")
    expect(read(current)).to include("phase" => "retired_executor", "executor_transition" => journal)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
  it "requires a fresh explicit signature before and after verification and retains the original" do
    record("launching")
    changed = "c" * 64
    allow(controller).to receive(:primary_signature).and_return(changed)
    expect { controller.run("finish") }.to raise_error(error, /editing source changed/)
    expect { controller.run("finish", preservation_signature: "bad") }.to raise_error(error, /exact SHA256/)
    expect { controller.run("finish", preservation_signature: "d" * 64) }.to raise_error(error, /editing source changed/)
    allow(controller).to receive(:primary_signature).and_return(changed, signature)
    expect { controller.run("finish", preservation_signature: changed) }.to raise_error(error, /checkpoint verification/)
    expect(read(journal)).to eq(state.merge("phase" => "launching"))
    allow(controller).to receive(:primary_signature).and_return(changed)
    result = controller.run("finish", preservation_signature: changed)
    expect(result.fetch("source_preservation")).to include("signature" => changed)
    expect(result.fetch("primary_signature")).to eq(signature)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
  it "keeps the journal intact on failed checkpoint guards" do
    record("launching")
    [ [ preflight, :verify_shared_dependencies ], [ preflight, :verify_configuration ], [ preflight, :validate_target ],
      [ preflight, :verify_evidence ], [ supervisor, :verify_absence ], [ supervisor, :verify_target ] ].each do |object, method|
      allow(object).to receive(method).and_raise(error, "unavailable")
      expect { controller.run("finish", preservation_signature: signature) }.to raise_error(error, /unavailable/)
      expect(read(journal)).to eq(state.merge("phase" => "launching"))
      allow(object).to receive(method).and_return(true)
    end
    write(journal, read(journal).merge("source_preservation" => { "signature" => "c" * 64 }))
    expect { controller.run("finish", preservation_signature: signature) }.to raise_error(error, /checkpoint changed/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "refuses unknown journal formats, unowned files and symlinked receipts" do
    record("complete")
    [ { "protocol" => 1.0 }, { "phase" => "unknown" }, { "kind" => "other" } ].each do |change|
      write(journal, state.merge(change))
      expect { controller.run("recover") }.to raise_error(error, /unsupported executor transition/)
    end
    File.chmod(0o644, journal)
    expect { controller.run("recover") }.to raise_error(error, /private regular file/)
    File.unlink(journal)
    File.symlink(current, journal)
    expect { controller.run("recover") }.to raise_error(Errno::ELOOP)
    expect { prepare }.to raise_error(error, /already owns/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "reads a protocol 1 receipt through the CLI and accepts preservation only on finish" do
    record("complete")
    script = File.expand_path("../../../bin/lib/dev_executor_handoff.rb", __dir__)
    args = [ RbConfig.ruby, script, "--workspace", root, "--preservation-signature", signature, "--mode" ]
    output, errors, status = Open3.capture3(*args, "finish")
    expect(status).to be_success, errors
    expect(JSON.parse(output)).to eq(read(journal))
    %w[prepare drain launch-plan abort recover].each do |mode|
      _, errors, status = Open3.capture3(*args, mode)
      expect(status.exitstatus).to eq(1)
      expect(JSON.parse(errors.lines.last)).to include("status" => "deferred", "reason" => "preservation checkpoints require finish")
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "refuses concurrent updates, target substitution, and finish-only options on other modes" do
    record("prepared")
    Paid::WorkerAdmission.with_controller_lock(File.join(directory, "update.lock")) do
      expect { controller.run("recover") }.to raise_error(error, /another controller/)
    end
    expect { controller.run("recover", target:) }.to raise_error(error, /recorded target/)
    expect { controller.run("drain", preservation_signature: signature) }.to raise_error(error, /require finish/)
    expect { Paid::DevWorkerGenerations.new(root).run }.to raise_error(error, /executor transition/)
    File.unlink(current)
    FileUtils.mkdir_p(File.join(root, "bin"))
    script = File.join(root, "bin/dev")
    FileUtils.cp(File.expand_path("../../../bin/dev", __dir__), script)
    output, status = Open3.capture2e("bash", script, "--detach")
    expect(status.exitstatus).to eq(1)
    expect(output).to include("recorded operating workspace")
  end
end
