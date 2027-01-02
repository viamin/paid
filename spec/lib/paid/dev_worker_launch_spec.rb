# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../bin/lib/dev_worker_launch"

RSpec.describe Paid::DevWorkerLaunch do
  let(:root) { Dir.mktmpdir("worker launch") }
  let(:generation) { File.join(root, "tmp/dev-worker-generations/fixture") }
  let(:source) { File.join(generation, "source") }
  let(:journal) { File.join(root, "tmp/dev-worker-generations/current.json") }
  let(:state) do
    { "phase" => "starting", "target" => "a" * 40, "source" => source, "new_readiness" => generation,
      "pool" => File.join(root, "pool") }
  end
  let(:launcher) { described_class.new(root, state, timeout: 0.1) }
  let(:error) { Paid::WorkerAdmission::AdmissionError }
  let(:signing) { instance_double(Paid::DevWorkerSigning, prepare: "b" * 64, verify: nil, verify_startup: nil) }
  let(:markers) { Paid::WorkerAdmission::RollingWorkerHandoff.readiness_paths(generation) }
  let(:workers) do
    markers.transform_values do
      { "workspace" => source, "revision" => state.fetch("target"), "service_identity" => "c" * 64, "boot_id" => "fresh" }
    end
  end

  before do
    FileUtils.mkdir_p(source)
    File.write(File.join(root, ".env"), "PRIVATE_TOKEN=fixture-token")
    allow(Paid::DevWorkerSigning).to receive(:new).and_return(signing)
    allow(launcher).to receive_messages(command: "", database_names: %w[primary cable], supervisor_running?: false, snapshot: workers)
    allow(launcher).to receive(:command).with("git", "rev-parse", "HEAD", cwd: source).and_return(state.fetch("target"))
    allow(launcher).to receive(:check_source)
  end

  after { FileUtils.remove_entry(root) }

  def publish
    markers.each { |role, path| Paid::WorkerAdmission.write_json(path, { "admission" => workers.fetch(role) }) }
  end

  def procfile = File.join(generation, "Procfile")

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "applies the pinned comment migration to the operating database before launching a standby" do
    state["comment_migration"] = "20270102000000"
    expect(launcher).to receive(:command).with("bin/rails", "db:migrate:up:primary", "VERSION=20270102000000",
      cwd: source, environment: hash_including("PAID_DEVELOPMENT_DATABASE" => "primary",
        "PAID_DEVELOPMENT_CABLE_DATABASE" => "cable", "PAID_SKIP_AUTO_SCHEMA_DUMP" => "1"), timeout: 60)
      .and_raise(error, "migration failed")
    expect(launcher).not_to receive(:launch_supervisor)
    expect { launcher.start }.to raise_error(error, /migration failed/)
    expect(state).not_to have_key("launch_requested")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011 DEVELOPMENT-ENVIRONMENT-UPDATE-014
  it "records launch intent before starting both standby workers and keeps credentials out of the Procfile" do
    allow(launcher).to receive(:launch_supervisor) do |cwd, file, socket, env|
      expect([ cwd, file, socket ]).to eq([ source, procfile, File.join(generation, "overmind.sock") ])
      expect(env.fetch("OVERMIND_AUTO_RESTART")).to eq("")
      expect(JSON.parse(File.read(journal)).fetch("launch_requested")).to be(true)
      publish
    end
    launcher.start
    text = File.read(procfile)
    expect(text).to include("PAID_DEVELOPMENT_DATABASE=primary", "PAID_WORKER_STANDBY=1", "worker_agent:", "worker_poll:")
    expect(Shellwords.split(text.lines.first)).to include("PAID_DEV_UPDATE_WORKSPACE=#{root}", "PAID_WORKER_SLOT_POOL_DIRECTORY=#{state.fetch("pool")}")
    expect(text + File.read(journal)).not_to include("fixture-token")
    expect(File.stat(procfile).mode & 0o777).to eq(0o600)
    expect(state.fetch("signing_digest")).to eq("b" * 64)
    expect(signing).to have_received(:verify)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
  it "rechecks a live replacement without recreating configuration" do
    state.merge!("launch_requested" => true, "signing_digest" => "b" * 64)
    publish
    allow(launcher).to receive(:supervisor_running?).and_return(true)
    expect(signing).to receive(:verify_recovery).with(source, anything, "b" * 64)
    expect(signing).not_to receive(:prepare)
    expect(launcher).not_to receive(:launch_supervisor)
    expect(launcher.start).to eq(workers)
    expect(File).not_to exist(File.join(source, ".env"))
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "preserves the existing configuration and refuses an unexpected worker Procfile" do
    File.write(procfile, "worker_agent: unexpected\n")
    expect(launcher).not_to receive(:launch_supervisor)
    expect { launcher.start }.to raise_error(error, /Procfile/)
    expect(File.read(procfile)).to eq("worker_agent: unexpected\n")
    expect(File.readlink(File.join(source, ".env"))).to eq(File.join(root, ".env"))
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "never repeats an uncertain launch or rewrites signing configuration during recovery" do
    state["launch_requested"] = true
    expect(signing).not_to receive(:prepare)
    expect(launcher).not_to receive(:launch_supervisor)
    expect { launcher.start }.to raise_error(error, /launch is uncertain/)
    expect(File).not_to exist(procfile)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
  it "refuses a signing digest different from the previous generation" do
    state["previous_source"] = { "signing_digest" => "a" * 64 }
    expect(launcher).not_to receive(:launch_supervisor)
    expect { launcher.start }.to raise_error(error, /signing configuration changed/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
  it "refuses a later handoff without a signing digest from the previous generation" do
    state["previous_source"] = {}
    expect(launcher).not_to receive(:launch_supervisor)
    expect { launcher.start }.to raise_error(error, /signing configuration is unavailable/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
  it "refuses a later handoff with an invalid signing digest from the previous generation" do
    state["previous_source"] = { "signing_digest" => "not-a-digest" }
    expect(launcher).not_to receive(:launch_supervisor)
    expect { launcher.start }.to raise_error(error, /signing configuration is unavailable/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
  it "refuses to launch when the key changes during setup" do
    allow(signing).to receive(:verify).and_raise(error, "signing configuration changed")
    expect(launcher).not_to receive(:launch_supervisor)
    expect { launcher.start }.to raise_error(error, /signing/)
    expect(File).not_to exist(journal)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "requires a fresh boot for every role and the original operating service" do
    publish
    expect { launcher.wait_for_workers(workers) }.to raise_error(error, /readiness timed out/)
    previous = workers.transform_values { |worker| worker.merge("boot_id" => "old", "service_identity" => "d" * 64) }
    expect { launcher.wait_for_workers(previous) }.to raise_error(error, /operating databases/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "rejects an unexpected checkout or revision" do
    publish
    workers.fetch("poll")["revision"] = "f" * 40
    expect { launcher.wait_for_workers }.to raise_error(error, /unexpected source/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "builds assets in the primary checkout and launches separate supervisors with the recorded databases" do
    external = File.join(root, "unrelated")
    File.write(external, "preserve")
    File.symlink(external, File.join(generation, "Procfile.primary"))
    File.write(File.join(root, "Procfile.dev"), "web: bin/dev-web\nworker_agent: old\nworker_poll: old\n")
    File.write(procfile, "worker_poll: PAID_DEVELOPMENT_DATABASE=primary PAID_DEVELOPMENT_CABLE_DATABASE=cable bin/dev-temporal-worker\n")
    allow(launcher).to receive(:launch_supervisor) do |_, _, _, env|
      expect(env.fetch("PAID_DEVELOPMENT_DATABASE")).to eq("primary")
      publish
    end
    previous = workers.transform_values { |worker| worker.merge("boot_id" => "old") }
    expect(launcher.cold_launch(previous)).to eq(workers)
    expect(launcher).to have_received(:command).with("yarn", "build", cwd: root, environment: anything, timeout: 120)
    expect(launcher).to have_received(:command).with("yarn", "build:css", cwd: root, environment: anything, timeout: 120)
    expect(launcher).to have_received(:launch_supervisor).with(source, procfile, File.join(generation, "overmind.sock"), anything)
    expect(launcher).to have_received(:launch_supervisor).with(root, File.join(generation, "Procfile.primary"), File.join(root, ".overmind.sock"), anything)
    expect(File.read(File.join(generation, "Procfile.primary"))).to eq("web: bin/dev-web\n")
    expect(File.read(external)).to eq("preserve")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "refuses a redirected worker Procfile before starting either supervisor" do
    File.symlink(File.join(root, ".env"), procfile)
    expect(launcher).not_to receive(:launch_supervisor)
    expect { launcher.cold_launch(workers) }.to raise_error(Errno::ELOOP)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "preserves existing readiness when a cold launch fails" do
    publish
    File.write(File.join(root, "Procfile.dev"), "web: bin/dev-web\n")
    File.write(procfile, "worker_poll: PAID_DEVELOPMENT_DATABASE=primary PAID_DEVELOPMENT_CABLE_DATABASE=cable bin/dev-temporal-worker\n")
    allow(launcher).to receive(:launch_supervisor).and_raise(error, "launch failed")
    expect { launcher.cold_launch(workers) }.to raise_error(error, /launch failed/)
    expect(markers.values.map { |path| JSON.parse(File.read(path)).fetch("admission") }).to eq(workers.values)
  end
end
