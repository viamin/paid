# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../bin/lib/dev_worker_generation_snapshot"

RSpec.describe Paid::DevWorkerGenerationSnapshot do
  let(:root) { Dir.mktmpdir("generation-snapshot") }
  let(:pool) { File.join(root, "tmp/pool") }
  let(:old_directory) { File.join(root, "tmp/old") }
  let(:new_directory) { File.join(root, "tmp/new") }
  let(:head) { git("rev-parse", "HEAD") }
  let(:previous) { { "new_readiness" => old_directory, "local_snapshot" => true } }
  let(:originals) { workers("old", 100) }
  let(:replacement) { workers("new", 110) }
  let(:controller) { described_class.new(root, old_directory, timeout: 1) }
  let(:state) do
    { "phase" => "bootstrap_starting", "target" => head, "generation" => "fixture", "source" => File.join(root, "new"),
      "bootstrap_originals" => originals, "old_readiness" => old_directory,
      "new_readiness" => new_directory, "pool" => pool }
  end

  before do
    allow(ENV).to receive(:fetch).with("RAILS_ENV", "development").and_return("development")
    FileUtils.mkdir_p([ directory, pool, new_directory ], mode: 0o700)
    git("init", "-b", "main")
    git("config", "user.name", "Snapshot fixture")
    git("config", "user.email", "snapshot@example.test")
    git("config", "core.hooksPath", File.join(root, ".git/hooks"))
    write(".gitignore", "tmp/\n")
    write("app/services/worker.rb", "initial\n")
    git("add", ".gitignore", "app/services/worker.rb")
    git("commit", "-m", "test: initialize fixture")
    allow(controller).to receive(:snapshot).and_return(originals)
    allow(controller).to receive(:check_cohort)
    allow(controller).to receive(:check_source)
  end

  after { FileUtils.remove_entry(root) }

  def directory = File.join(root, "tmp/dev-worker-generations")
  def journal = File.join(directory, "current.json")

  def git(*arguments)
    env = ENV.keys.grep(/\AGIT_/).to_h { |key| [ key, nil ] }
    output, errors, status = Open3.capture3(env, "git", "-C", root, *arguments)
    raise errors unless status.success?

    output.strip
  end

  def write(path, content)
    file = File.join(root, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, content)
  end

  def workers(name, pid)
    %w[poll agent].each_with_index.to_h do |role, offset|
      [ role, { "pid" => pid + offset, "process_start_ticks" => pid + offset, "revision" => head,
                "workspace" => File.join(root, name), "boot_id" => SecureRandom.uuid, "service_identity" => "a" * 64,
                "slot_pool" => { "directory" => pool }, "profiles" => { role => { "workflow_slots" => 2 } } } ]
    end
  end

  def prepare(prior = nil, revision: nil)
    controller.prepare(prior, local_only: true, revision:) { |old| expect(old).to eq(originals) }
  end

  def prepare_standby
    allow(controller).to receive(:snapshot).and_return(replacement)
    Paid::WorkerAdmission::RollingWorkerHandoff.readiness_paths(new_directory).each do |role, path|
      Paid::WorkerAdmission.write_json("#{path}.admission.request",
        { "kind" => "standby", "boot_id" => replacement.fetch(role).fetch("boot_id") })
    end
  end

  def request_paths
    Dir.glob(File.join(new_directory, "*.admission.request"))
  end

  def acknowledge
    state.merge!("phase" => "bootstrap_activating", "bootstrap_replacement" => replacement,
      "bootstrap_admission_generation" => "ack-fixture")
    Paid::WorkerAdmission.write_json(File.join(root, "tmp/worker-admission.json"),
      { "phase" => "acknowledged", "update_phase" => "stopped", "generation" => "ack-fixture",
        "workspace" => state["coordinated_maintenance"] ? originals.fetch("poll").fetch("workspace") : root,
        "target_revision" => head, "snapshots" => originals })
    allow(controller).to receive(:original_present?).and_return(false)
    prepare_standby
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011 DEVELOPMENT-ENVIRONMENT-UPDATE-012
  it "captures only local source and records the original cohort before launch" do
    write("app/services/worker.rb", "changed\n")
    result = prepare
    expect(result.fetch("phase")).to eq("bootstrap_starting")
    expect(result.fetch("bootstrap_originals")).to eq(originals)
    expect(JSON.parse(File.read(journal))).to eq(result)
    expect(File.read(File.join(result.fetch("source"), "app/services/worker.rb"))).to eq("changed\n")
    expect(git("rev-parse", "HEAD")).to eq(head)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
  it "defers incompatible initial changes before capture or hooks" do
    write("app/temporal/workflows/pending.rb", "pending\n")
    expect { prepare }.to raise_error(Paid::WorkerAdmission::AdmissionError, /already-adopted/)
    expect(Dir.children(directory)).to be_empty
    expect(git("branch", "--list", "paid/local-snapshot/*")).to be_empty
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
  it "defers an upstream revision absent from the primary checkout before capture" do
    git("clone", "--bare", root, File.join(root, "tmp/upstream"))
    git("remote", "add", "origin", File.join(root, "tmp/upstream"))
    write("app/services/worker.rb", "local\n")
    git("commit", "-am", "test: local change")
    expect { controller.prepare(nil, local_only: false) { raise "unexpected preflight" } }
      .to raise_error(Paid::WorkerAdmission::AdmissionError, /integrate upstream/)
    expect(Dir.children(directory)).to be_empty
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-012
  it "discards an unchanged snapshot without recording a generation" do
    expect(prepare(previous)).to be_nil
    expect(Dir.children(directory)).to be_empty
    expect(git("branch", "--list", "paid/local-snapshot/*")).to be_empty
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
  it "requires an immutable cohort and a full commit SHA for a pinned snapshot" do
    expect { prepare(nil, revision: head) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /immutable/)
    expect { prepare(previous, revision: head[0, 8]) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /full commit/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
  it "checks ancestry against both the primary and every worker revision" do
    expect(originals.fetch("poll").fetch("revision")).to eq(head)
    write("app/services/worker.rb", "newer\n")
    git("commit", "-am", "test: newer source")
    expect { prepare(previous, revision: head) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /must descend/)
    originals.fetch("poll")["revision"] = git("rev-parse", "HEAD")
    git("reset", "--soft", head)
    expect { prepare(previous, revision: head) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /must descend/)
    expect(Dir.children(directory)).to be_empty
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-020
  it "discards an incompatible pinned tree and captures only a compatible committed descendant" do
    expect(originals.fetch("poll").fetch("revision")).to eq(head)
    write("config/worker.yml", "pending\n")
    git("add", "config/worker.yml")
    git("commit", "-m", "test: incompatible source")
    expect { prepare(previous, revision: git("rev-parse", "HEAD")) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /maintenance/)
    expect(Dir.children(directory)).to be_empty
    git("rm", "config/worker.yml")
    write("app/services/worker.rb", "committed\n")
    git("commit", "-am", "test: compatible source")
    revision = git("rev-parse", "HEAD")
    write("app/services/worker.rb", "pending\n")
    result = prepare(previous, revision:)
    expect(result.fetch("phase")).to eq("starting")
    expect(result.fetch("target")).to eq(revision)
    expect(File.read(File.join(result.fetch("source"), "app/services/worker.rb"))).to eq("committed\n")
    expect(File.read(File.join(root, "app/services/worker.rb"))).to eq("pending\n")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "checks the replacement checkout with the bounded worker Git reader before draining" do
    prepare_standby
    git("worktree", "add", "--detach", state.fetch("source"), head)
    replacement.each_value do |worker|
      worker["deployment_revision"] = "development:#{head}:#{Digest::SHA256.hexdigest("")}"
    end
    allow(controller).to receive(:check_source).and_call_original
    allow(controller).to receive(:stop_originals).and_return(false)

    expect(controller.recover(state)).to be_nil
    expect(JSON.parse(File.read(journal)).fetch("phase")).to eq("bootstrap_draining")
    File.write(File.join(state.fetch("source"), "unexpected"), "dirty")
    expect { controller.recover(state) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /clean, fixed revision/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "keeps a verified standby recorded through drain failure and refuses a changed boot" do
    prepare_standby
    allow(controller).to receive(:stop_originals).and_raise(Paid::WorkerAdmission::AdmissionError, "still active")
    expect { controller.recover(state) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /still active/)
    recorded = JSON.parse(File.read(journal))
    expect(recorded.fetch("phase")).to eq("bootstrap_draining")
    expect(recorded.fetch("bootstrap_replacement")).to eq(replacement)
    replacement.fetch("poll")["boot_id"] = "changed"
    expect { controller.recover(recorded) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /standby boot changed/)
    expect(request_paths.size).to eq(2)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "rejects a same-revision replacement from a different checkout before draining" do
    prepare_standby
    replacement.fetch("poll")["workspace"] = File.join(root, "other")
    expect(controller).not_to receive(:stop_originals)
    expect { controller.recover(state) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /snapshot source/)
    expect(File).not_to exist(journal)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "rejects a service mismatch or invalid source before draining" do
    prepare_standby
    replacement.fetch("agent")["service_identity"] = "b" * 64
    expect { controller.recover(state) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /databases/)
    replacement.fetch("agent")["service_identity"] = "a" * 64
    allow(controller).to receive(:check_source).and_raise(Paid::WorkerAdmission::AdmissionError, "source changed")
    expect { controller.recover(state) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /source changed/)
    expect(File).not_to exist(journal)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "does not repeat a partially recorded stop" do
    prepare_standby
    state.merge!("phase" => "bootstrap_draining", "bootstrap_replacement" => replacement,
      "bootstrap_stop_requested" => [ "100:100" ])
    expect(controller).not_to receive(:stop_process)
    expect { controller.recover(state) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /uncertain/)
  end

  it "verifies coordinated maintenance against the immutable original source" do # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    state["coordinated_maintenance"] = true
    acknowledge
    expect { controller.recover(state) }.to raise_error(Errno::ENOENT)
    old = originals.fetch("poll").fetch("workspace")
    FileUtils.mkdir_p(File.join(old, "tmp"))
    FileUtils.cp(File.join(root, "tmp/worker-admission.json"), File.join(old, "tmp/worker-admission.json"))
    expect(controller.recover(state).fetch("phase")).to eq("adopted")
    expect(request_paths).to be_empty
  end

  it "aborts an exclusive drain when the target changes before stop" do # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    prepare_standby
    state.merge!("phase" => "bootstrap_draining", "coordinated_maintenance" => true, "bootstrap_replacement" => replacement)
    allow(controller).to receive(:snapshot).and_return(replacement, originals)
    drain = instance_double(Paid::WorkerAdmission::Drain, acquire: nil, close: nil)
    expect(Paid::WorkerAdmission::Drain).to receive(:new).with(originals.fetch("poll").fetch("workspace"), anything,
      head, anything, gate_paths: anything).and_return(drain)
    expect(drain).to receive(:abort)
    expect(controller).not_to receive(:stop_process)
    expect { controller.recover(state) { raise Paid::WorkerAdmission::AdmissionError, "source changed" } }
      .to raise_error(Paid::WorkerAdmission::AdmissionError, /source changed/)
    expect(request_paths.size).to eq(2)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "keeps both replacements fenced while an original is live or the acknowledgement is missing" do
    acknowledge
    allow(controller).to receive(:original_present?).and_return(true)
    expect { controller.recover(state) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /original/)
    allow(controller).to receive(:original_present?).and_return(false)
    state["bootstrap_admission_generation"] = "different"
    expect { controller.recover(state) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /acknowledgement/)
    expect(request_paths.size).to eq(2)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "resumes a partial standby release only for the recorded boots" do
    acknowledge
    File.unlink(request_paths.first)
    recorded = JSON.parse(JSON.generate(replacement))
    state["bootstrap_replacement"] = recorded
    replacement.fetch("poll")["boot_id"] = "changed"
    expect { controller.recover(state) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /boot changed/)
    expect(request_paths.size).to eq(1)
    replacement.fetch("poll")["boot_id"] = recorded.fetch("poll").fetch("boot_id")
    expect(controller.recover(state).fetch("phase")).to eq("active")
    expect(request_paths).to be_empty
    expect(JSON.parse(File.read(journal))).to eq(state)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "records stop intent only after SDK acknowledgement and covers all four gates" do
    prepare_standby
    allow(controller).to receive(:snapshot).and_return(replacement, replacement, originals, replacement)
    drain = instance_double(Paid::WorkerAdmission::Drain, generation: "ack-fixture", close: nil)
    allow(Paid::WorkerAdmission::Drain).to receive(:new) do |*_, gate_paths:|
      expect(gate_paths.size).to eq(4)
      drain
    end
    expect(drain).to receive(:acquire).with(1).ordered
    expect(drain).to receive(:checkpoint).with("stopping").ordered
    expect(controller).to receive(:stop_process).twice.ordered do |worker|
      intent = JSON.parse(File.read(journal)).fetch("bootstrap_stop_requested")
      expect(intent).to include("#{worker.fetch("pid")}:#{worker.fetch("process_start_ticks")}")
    end
    expect(drain).to receive(:checkpoint).with("stopped").ordered
    allow(controller).to receive(:original_present?).and_return(false)
    Paid::WorkerAdmission.write_json(File.join(root, "tmp/worker-admission.json"),
      { "phase" => "acknowledged", "update_phase" => "stopped", "generation" => "ack-fixture",
        "workspace" => root, "target_revision" => head, "snapshots" => originals })
    expect(controller.recover(state).fetch("phase")).to eq("active")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "never signals a worker on SDK drain timeout" do
    prepare_standby
    allow(controller).to receive(:snapshot).and_return(replacement, replacement, originals)
    drain = instance_double(Paid::WorkerAdmission::Drain, close: nil)
    allow(Paid::WorkerAdmission::Drain).to receive(:new).and_return(drain)
    allow(drain).to receive(:acquire).and_raise(Paid::WorkerAdmission::AdmissionError, "drain timed out")
    expect(controller).not_to receive(:stop_process)
    expect { controller.recover(state) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /timed out/)
    expect(request_paths.size).to eq(2)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "refuses activation while another controller owns the pool" do
    acknowledge
    write("tmp/pool/rolling-handoff.json", "another owner")
    expect { controller.recover(state) }.to raise_error(Paid::WorkerAdmission::AdmissionError, /shared pool/)
    expect(request_paths.size).to eq(2)
  end
end
