# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../bin/lib/dev_worker_supervisor"
require_relative "../../../bin/lib/rolling_worker_identity"

RSpec.describe Paid::DevWorkerSupervisor do
  let(:root) { Dir.mktmpdir("worker-supervisor") }
  let(:proc_root) { File.join(root, "proc") }
  let(:supervisor) { described_class.new(root, proc_root:, environment: {}) }
  let(:error) { Paid::WorkerAdmission::AdmissionError }
  let(:socket) { File.join(root, ".overmind.sock") }
  let(:source) { File.join(root, "tmp/dev-worker-generations/current/source") }
  let(:marker) { File.join(root, "ready") }

  before do
    FileUtils.mkdir_p([ proc_root, source ])
    File.write(File.join(proc_root, "stat"), "btime 1000\n")
    File.write(marker, "{}")
    File.utime(1, 1, marker)
    process(1, 0, %w[init])
  end

  after { FileUtils.remove_entry(root) }

  def process(pid, parent, args, cwd: root, environment: {})
    directory = File.join(proc_root, pid.to_s)
    FileUtils.mkdir_p(directory)
    File.write(File.join(directory, "stat"), "#{pid} (process) S #{parent} #{([ 0 ] * 17).join(" ")} #{pid * 10}\n")
    File.write(File.join(directory, "cmdline"), args.join("\0") + "\0")
    File.write(File.join(directory, "comm"), File.basename(args.first))
    File.write(File.join(directory, "environ"), environment.map { |key, value| "#{key}=#{value}" }.join("\0"))
    File.symlink(cwd, File.join(directory, "cwd"))
    File.symlink(File.join(root, "tmux"), File.join(directory, "exe"))
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "requires both service rows to be dead and checks for surviving web and job processes" do
    stopped = "PROCESS PID STATUS\nweb 10 dead\njobs 11 dead\n"
    expect(supervisor.control_plane_stopped?(stopped.sub("11 dead", "11 running"), source)).to be(false)
    expect(supervisor.control_plane_stopped?(stopped, source)).to be(true)
    process(12, 1, [ "ruby", File.join(source, "bin/jobs") ], cwd: source)
    expect(supervisor.control_plane_stopped?(stopped, source)).to be(false)
    FileUtils.remove_entry(File.join(proc_root, "12"))
    process(13, 1, [ "puma 7.0.0" ])
    expect(supervisor.control_plane_stopped?(stopped, source)).to be(false)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008 DEVELOPMENT-ENVIRONMENT-UPDATE-014
  it "recognizes a recorded operating source and returns only signing variables" do
    Paid::WorkerAdmission.write_json(File.join(root, "tmp/dev-worker-generations/current.json"), { "source" => source })
    process(10, 1, %w[overmind start --socket .overmind.sock -c worker_poll,worker_agent], cwd: source,
      environment: { "SECRET_KEY_BASE" => "fixture", "OTHER" => "private" })
    expect(supervisor.primary_can_retire?).to be(true)
    expect(supervisor.signing_environment).to eq("SECRET_KEY_BASE" => "fixture")
    process(11, 1, %w[overmind start --socket another.sock --any-can-die])
    expect(supervisor.primary_can_retire?).to be(true)
    process(12, 1, %w[overmind start --any-can-die])
    expect(supervisor.primary_can_retire?).to be(false)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "rejects auto-restart and incomplete retirement permissions" do
    process(10, 1, %w[overmind start --any-can-die], environment: { "OVERMIND_AUTO_RESTART" => "worker_agent" })
    expect(supervisor.primary_can_retire?).to be(false)
    File.write(File.join(proc_root, "10/environ"), "")
    File.write(File.join(proc_root, "10/cmdline"), %w[overmind start -c worker_poll].join("\0"))
    expect(supervisor.primary_can_retire?).to be(false)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
  it "does not treat inaccessible processes as observed signing environments" do
    process(10, 1, %w[overmind start])
    allow(File).to receive(:realpath).and_call_original
    allow(File).to receive(:realpath).with(File.join(proc_root, "10/cwd")).and_raise(Errno::EACCES)
    expect(supervisor.signing_environment).to be_nil
  end

  def orphan_workers
    File.write(File.join(root, "tmux"), "")
    process(130, 1, %w[tmux])
    %w[poll agent].each_with_index.to_h do |role, index|
      process(100 + index, 110 + index, %w[ruby])
      process(110 + index, 120 + index, [ "bash", "bin/dev-temporal-worker", "--mode=#{role}" ])
      process(120 + index, 130, [ "sh", "/tmp/overmind-fixture/worker_#{role}" ])
      [ role, { "pid" => 100 + index, "workspace" => root, "revision" => "a" * 40 } ]
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "requires a stale socket, unchanged wrappers and both panes under one tmux server" do
    workers = orphan_workers
    allow(supervisor).to receive(:wrapper_unchanged?).and_return(true)
    expect(supervisor.orphan_can_retire?(workers)).to be(true)
    server = UNIXServer.new(socket)
    expect(supervisor.orphan_can_retire?(workers)).to be(false)
    server.close
    expect(supervisor.orphan_can_retire?(workers)).to be(true)
    allow(supervisor).to receive(:wrapper_unchanged?).and_return(false)
    expect(supervisor.orphan_can_retire?(workers)).to be(false)
    allow(supervisor).to receive(:wrapper_unchanged?).and_return(true)
    File.write(File.join(proc_root, "110/cmdline"), "unknown-wrapper\0")
    expect(supervisor.orphan_can_retire?(workers)).to be(false)
  ensure
    server&.close unless server&.closed?
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
  it "rejects orphan retirement when a primary supervisor is still live" do
    workers = orphan_workers
    allow(supervisor).to receive(:wrapper_unchanged?).and_return(true)
    process(200, 1, %w[overmind start])
    expect(supervisor.orphan_can_retire?(workers)).to be(false)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011 DEVELOPMENT-ENVIRONMENT-UPDATE-014
  context "when recovering a recorded orphan conversion" do
    let(:workers) { orphan_workers }
    let(:identity) { Paid::WorkerAdmission::RollingWorkerIdentity }

    before do
      Paid::WorkerAdmission.write_json(File.join(root, "tmp/dev-worker-generations/current.json"),
        { "phase" => "bootstrap_starting", "bootstrap_originals" => workers, "old_readiness" => root })
      process(140, 130, [ "sh", "/tmp/overmind-fixture/web" ])
      process(142, 140, %w[bash bin/dev-web])
      process(141, 142, %w[puma])
      File.write(File.join(root, "ruby"), "")
      File.unlink(File.join(proc_root, "141/exe"))
      File.symlink(File.join(root, "ruby"), File.join(proc_root, "141/exe"))
      allow(supervisor).to receive(:wrapper_unchanged?).and_return(true)
      allow(supervisor).to receive(:verify_listeners).and_raise(error, "not a listener")
      allow(supervisor).to receive(:verify_listeners).with(141).and_return(nil)
      allow(identity).to receive(:snapshot).and_return(workers)
      [ 100, 101, 130, 140, 141, 142 ].each do |pid|
        File.write(File.join(proc_root, pid.to_s, "environ"), "SECRET_KEY_BASE=fixture\0OTHER=private")
      end
    end

    it "recovers only the signing variables from the verified primary cohort" do
      expect(supervisor.signing_environment).to eq("SECRET_KEY_BASE" => "fixture")
    end

    it "verifies the previous generation and the primary web server after the original workers retire" do
      workers.each_value { |worker| worker["workspace"] = source }
      Paid::WorkerAdmission.write_json(File.join(root, "tmp/dev-worker-generations/current.json"),
        { "phase" => "starting", "old_readiness" => root, "old_revision" => "a" * 40,
          "previous_source" => { "source" => source, "signing_digest" => "b" * 64 } })
      allow(supervisor).to receive(:check_source)
      expect(supervisor.signing_environment).to eq("SECRET_KEY_BASE" => "fixture")
      workers.fetch("poll")["revision"] = "c" * 40
      expect(supervisor.signing_environment).to be_nil
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011
    it "rejects starting recovery when a recorded worker is under another process chain" do
      workers.each_value { |worker| worker["workspace"] = source }
      Paid::WorkerAdmission.write_json(File.join(root, "tmp/dev-worker-generations/current.json"),
        { "phase" => "starting", "old_readiness" => root, "old_revision" => "a" * 40,
          "previous_source" => { "source" => source, "signing_digest" => "b" * 64 } })
      process(131, 1, %w[other-server])
      File.write(File.join(proc_root, "120/stat"), "120 (process) S 131 #{([ 0 ] * 17).join(" ")} 1200")
      allow(supervisor).to receive(:check_source)

      expect(supervisor.signing_environment).to be_nil
    end

    it "rejects a listener attached to a different pane or launcher" do
      File.write(File.join(proc_root, "140/cmdline"), "sh\0/tmp/overmind-fixture/jobs\0")
      expect(supervisor.signing_environment).to be_nil
      File.write(File.join(proc_root, "140/cmdline"), "sh\0/tmp/overmind-fixture/web\0")
      File.write(File.join(proc_root, "142/cmdline"), "bash\0bin/other\0")
      expect(supervisor.signing_environment).to be_nil
    end

    it "uses the verified launcher when Puma has erased its environment" do
      File.write(File.join(proc_root, "141/environ"), "puma\0\0")
      expect(supervisor.signing_environment).to eq("SECRET_KEY_BASE" => "fixture")
      File.write(File.join(proc_root, "142/environ"), "SECRET_KEY_BASE=other")
      expect(supervisor.signing_environment).to be_nil
    end

    it "rejects erased worker environments even when signing variables are absent everywhere" do
      [ 100, 101, 130, 140, 141, 142 ].each do |pid|
        File.write(File.join(proc_root, pid.to_s, "environ"), "OTHER=private")
      end
      expect(supervisor.signing_environment).to eq({})
      File.write(File.join(proc_root, "100/environ"), "")
      expect(supervisor.signing_environment).to be_nil
    end

    it "rejects duplicate signing variables even when the last value matches" do
      File.write(File.join(proc_root, "100/environ"), "SECRET_KEY_BASE=other\0SECRET_KEY_BASE=fixture")
      expect(supervisor.signing_environment).to be_nil
    end

    it "refuses a changed worker or a different web signing environment" do
      allow(identity).to receive(:snapshot).and_return({})
      expect(supervisor.signing_environment).to be_nil
      allow(identity).to receive(:snapshot).and_return(workers)
      File.write(File.join(proc_root, "141/environ"), "SECRET_KEY_BASE=different")
      expect(supervisor.signing_environment).to be_nil
    end

    it "refuses an unowned listener and a live primary socket" do
      File.write(File.join(proc_root, "140/stat"), "140 (process) S 1 #{([ 0 ] * 17).join(" ")} 1400")
      expect(supervisor.signing_environment).to be_nil
      File.write(File.join(proc_root, "140/stat"), "140 (process) S 130 #{([ 0 ] * 17).join(" ")} 1400")
      server = UNIXServer.new(socket)
      expect(supervisor.signing_environment).to be_nil
    ensure
      server&.close
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "allows retired primary worker rows only and rejects malformed or dead services" do
    status = "PROCESS PID STATUS\nworker_poll 1 dead\nworker_agent 2 dead\nweb 3 running\n"
    expect { supervisor.verify_status(socket, status) }.not_to raise_error
    expect { supervisor.verify_status("worker.sock", status) }.to raise_error(error, /dead service/)
    expect { supervisor.verify_status(socket, status + "js 4 dead\n") }.to raise_error(error, /dead service/)
    expect { supervisor.verify_status(socket, "unknown status") }.to raise_error(error, /unknown supervisor status/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "requires prior-container markers, absent process instances and unowned admission" do
    paths = { "poll" => marker }
    process(100, 1, %w[sleep 10])
    workers = { "poll" => { "pid" => 100, "process_start_ticks" => 1000 } }
    expect { supervisor.verify_cold_start(paths, workers, source) }.to raise_error(error, /still exists/)
    workers.fetch("poll")["process_start_ticks"] = 1
    expect { supervisor.verify_cold_start(paths, workers, source) }.not_to raise_error
    File.write(marker, "{}")
    expect { supervisor.verify_cold_start(paths, workers, source) }.to raise_error(error, /earlier container/)
    File.write("#{marker}.admission.request", "{}")
    expect { supervisor.verify_cold_start(paths, workers, source) }.to raise_error(error, /admission/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "checks working directories only for potential service owners" do
    process(100, 1, %w[sleep 10])
    allow(File).to receive(:realpath).and_call_original
    allow(File).to receive(:realpath).with(File.join(proc_root, "100/cwd")).and_raise(Errno::EACCES)
    expect { supervisor.verify_cold_start({ "poll" => marker }, {}, source) }.not_to raise_error
    File.write(File.join(proc_root, "100/cmdline"), "bin/dev-temporal-worker")
    expect { supervisor.verify_cold_start({ "poll" => marker }, {}, source) }.to raise_error(Errno::EACCES)
    process(101, 1, %w[bin/dev-temporal-worker], cwd: source)
    allow(File).to receive(:realpath).with(File.join(proc_root, "100/cwd")).and_return(root)
    expect { supervisor.verify_cold_start({ "poll" => marker }, {}, source) }.to raise_error(error, /live services/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "treats an overlong generated socket pathname as absent instead of raising" do
    long_source = File.join(root, "tmp/dev-worker-generations/current", "s" * 120, "source")
    FileUtils.mkdir_p(long_source)
    expect(File.join(File.dirname(long_source), "overmind.sock").bytesize).to be > 108
    expect { supervisor.verify_cold_start({ "poll" => marker }, {}, long_source) }.not_to raise_error
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "requires exactly one healthy web descendant in the primary source" do
    process(100, 1, %w[sh])
    process(101, 100, %w[puma])
    process(102, 100, %w[puma], cwd: source)
    process(103, 1, %w[puma])
    status = "PROCESS PID STATUS\nweb 100 running\n"
    allow(supervisor).to receive(:verify_web_health).and_raise(error, "listener")
    allow(supervisor).to receive(:verify_web_health).with(101, root).and_return(true)
    expect { supervisor.verify_web_service(status, root) }.not_to raise_error
    expect(supervisor).not_to have_received(:verify_web_health).with(102, root)
    expect(supervisor).not_to have_received(:verify_web_health).with(103, root)
    allow(supervisor).to receive(:verify_web_health).with(100, root).and_return(true)
    expect { supervisor.verify_web_service(status, root) }.to raise_error(error, /ownership/)
    expect { supervisor.verify_web_service(status.sub("running", "dead"), root) }.to raise_error(error, /not running/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "requires every loopback listener to belong to the web process" do
    FileUtils.mkdir_p([ File.join(proc_root, "net"), File.join(proc_root, "1/fd") ])
    table = File.join(proc_root, "net/tcp")
    File.symlink("socket:[111]", File.join(proc_root, "1/fd/3"))
    File.write(table, "header\n0: 0100000A:0BB8 00000000:0000 0A 0:0 0:0 0 1001 0 111\n")
    expect { supervisor.verify_web_health(1, root) }.to raise_error(error, /listener/)
    File.write(table, "header\n0: 0100007F:0BB8 00000000:0000 0A 0:0 0:0 0 1001 0 222\n")
    expect { supervisor.verify_web_health(1, root) }.to raise_error(error, /listener/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "verifies health and nonempty compiled assets against the recorded build" do
    allow(supervisor).to receive(:verify_listeners)
    allow(supervisor).to receive(:compiled_assets).with(root).and_return(
      "/assets/application-aaa.css" => Digest::SHA256.hexdigest("css"),
      "/assets/application-bbb.js" => Digest::SHA256.hexdigest("compiled js")
    )
    http = instance_double(Net::HTTP)
    allow(Net::HTTP).to receive(:start).and_yield(http)
    allow(http).to receive(:get).and_return(double(code: "200", body: "ok"), double(code: "200", body: "css"),
      double(code: "200", body: "compiled js"))
    expect { supervisor.verify_web_health(1, root) }.not_to raise_error
    expect(http).to have_received(:get).with("/assets/application-aaa.css")
    expect(http).to have_received(:get).with("/assets/application-bbb.js")
    allow(http).to receive(:get).and_return(double(code: "500", body: "error"))
    expect { supervisor.verify_web_health(1, root) }.to raise_error(error, /health response/)
    %w[empty stale].each do |kind|
      allow(http).to receive(:get).and_return(double(code: "200", body: "ok"), double(code: "200", body: kind == "empty" ? "" : "old"))
      expect { supervisor.verify_web_health(1, root) }.to raise_error(error, /compiled asset/)
    end
  end
end
