# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../bin/lib/dev_executor_supervisor"

RSpec.describe Paid::DevExecutorSupervisor do
  let(:root) { Dir.mktmpdir("executor-supervisor") }
  let(:proc_root) { File.join(root, "proc") }
  let(:environment) { {} }
  let(:supervisor) { described_class.new(root, proc_root:, environment:) }
  let(:pane_rows) { [] }
  let(:on_panes) { -> { } }
  let(:target) { File.join(root, "target") }
  let(:state) { { "target" => target, "revision" => "a" * 40, "readiness" => File.join(target, "tmp/executor") } }

  before do
    FileUtils.mkdir_p([ proc_root, target, generation ], mode: 0o700)
    %w[tmux bash ruby overmind].each { |name| File.write(File.join(root, name), "") }
  end

  after { FileUtils.remove_entry(root) }

  def generation = File.join(root, "tmp/dev-worker-generations/recorded")
  def source = File.join(generation, "source")
  def error = Paid::WorkerAdmission::AdmissionError
  def path(pid, name) = File.join(proc_root, pid.to_s, name)
  def cmdline(pid, args) = File.binwrite(path(pid, "cmdline"), args.join("\0") + "\0")

  def process(pid, parent, args, cwd: root, comm: "sh", exe: "bash", ticks: pid * 10)
    FileUtils.mkdir_p(path(pid, "fd"))
    File.write(path(pid, "stat"), "#{pid} (#{comm}) S #{parent} #{'0 ' * 17}#{ticks}")
    File.write(path(pid, "comm"), comm)
    cmdline(pid, args)
    File.symlink(cwd, path(pid, "cwd"))
    File.symlink(File.join(root, exe), path(pid, "exe"))
  end

  def panes(workspace, label)
    process(130, 1, [ "tmux", "-L", label ], cwd: workspace, comm: "tmux: server", exe: "tmux")
    process(140, 130, %w[sh /tmp/overmind-fixture/web], cwd: workspace)
    process(150, 130, %w[sh /tmp/overmind-fixture/jobs], cwd: workspace)
    process(141, 140, %w[bin/dev-web], cwd: workspace)
    process(151, 150, %w[bin/jobs], cwd: workspace)
    File.write(File.join(workspace, "Procfile.dev"), "web: bin/dev-web\njobs: bin/jobs\n")
    pane_rows.replace([ [ "web", "%1", 140, 0, workspace ], [ "jobs", "%2", 150, 0, workspace ] ])
    allow(supervisor).to receive(:overmind_status).and_return(nil)
    allow(supervisor).to receive(:tmux) do |cwd, socket, *args|
      expect([ cwd, socket ]).to eq([ workspace, label ])
      if args.first == "display-message"
        "130"
      else
        on_panes.call
        pane_rows.map { |row| [ File.basename(workspace), *row, "owned-pane" ].join("\t") }.join("\n")
      end
    end
  end

  def recorded_controller
    FileUtils.mkdir_p([ source, File.join(proc_root, "net") ])
    Paid::WorkerAdmission.write_json(File.join(generation, "../current.json"),
      phase: "active", local_snapshot: true, source: source, new_readiness: generation)
    panes(source, "overmind-source-fixture")
    FileUtils.cp(File.join(source, "Procfile.dev"), File.join(generation, "Procfile.primary"))
    File.chmod(0o600, File.join(generation, "Procfile.primary"))
    process(120, 1, primary_args, cwd: source, comm: "overmind", exe: "overmind")
    process(125, 120, %w[tmux -L overmind-source-fixture new-session], cwd: source, exe: "tmux")
    process(170, 1, %w[tmux -L overmind-source-sdk], cwd: source, comm: "tmux: server", exe: "tmux")
    File.symlink("socket:[700]", path(120, "fd/3"))
    File.write(File.join(proc_root, "net/unix"), "header\n0: 02 00 00010000 0001 01 700 #{supervisor.primary_socket}\n")
  end

  def primary_args
    [ "overmind", "start", "--root", source, "--procfile", File.join(generation, "Procfile.primary"),
      "--socket", supervisor.primary_socket ]
  end

  def sdk_args(name = "Procfile")
    [ "overmind", "start", "--daemonize", "--any-can-die", "--no-port", "--timeout", "45",
      "--root", source, "--procfile", File.join(generation, name), "--socket", File.join(generation, "overmind.sock") ]
  end

  context "with an orphaned primary" do
    before do
      Paid::WorkerAdmission.write_json(File.join(generation, "../current.json"), phase: "active", local_snapshot: true,
        source: File.join(root, "unavailable"))
      panes(root, "overmind-#{File.basename(root)}-fixture")
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "captures the server and every service descendant while retaining dead worker panes" do
      File.open(File.join(root, "Procfile.dev"), "a") { |file| file.puts("worker_poll: bin/dev-temporal-worker") }
      pane_rows << [ "worker_poll", "%3", 160, 1, "" ]
      records = supervisor.primary_processes
      expect(records.keys).to match_array(%w[130 140 141 150 151])
      expect(records.fetch("130").fetch("supervisor")).to include("kind" => "orphan_tmux", "pid" => 130)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "defers for a foreign pane, unknown parent or changed tmux owner" do
      pane_rows.first[-1] = root + "\towned-pane"
      expect { supervisor.primary_processes }.to raise_error(error, /pane ownership/)
      pane_rows.first[-1] = root
      pane_rows << [ "foreign", "%3", 160, 1, "" ]
      expect { supervisor.primary_processes }.to raise_error(error, /pane ownership/)
      pane_rows.pop
      File.write(path(150, "stat"), File.read(path(150, "stat")).sub(" S 130 ", " S 999 "))
      expect { supervisor.primary_processes }.to raise_error(error, /pane process/)
      allow(supervisor).to receive(:tmux).and_return("999")
      expect { supervisor.primary_processes }.to raise_error(error, /socket owner/)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "refuses a replacement server or pane during discovery" do
      allow(supervisor).to receive(:process_snapshot).and_wrap_original do |method, deadline|
        records = method.call(deadline)
        records.fetch(150)["start_ticks"] += 1
        records
      end
      expect { supervisor.primary_processes }.to raise_error(error, /pane changed/)
      allow(supervisor).to receive(:process_snapshot).and_call_original
      allow(self).to receive(:on_panes).and_return(-> { File.write(path(130, "stat"), File.read(path(130, "stat")).sub("1300", "1301")) })
      expect { supervisor.primary_processes }.to raise_error(error, /supervisor changed/)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-017
    it "refuses orphan discovery with a live primary or for a target" do
      process(160, 1, [ "overmind" ], comm: "overmind", exe: "overmind")
      expect { supervisor.primary_processes }.to raise_error(error, /live primary/)
      expect { supervisor.target_services(state, {}) }.to raise_error(error, /supervisor ownership/)
    end
  end

  context "with a recorded primary and missing socket pathname" do
    before { recorded_controller }

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "uses the configured socket for both the status request and kernel ownership" do
      socket = File.join(root, "primary-control.sock")
      environment["PAID_DEV_UPDATE_OVERMIND_SOCKET"] = socket
      cmdline(120, primary_args)
      expect(supervisor).to receive(:overmind_status).with(root, socket).twice.and_return(nil)
      expect { supervisor.primary_processes }.to raise_error(error, /kernel socket/)
      File.write(File.join(proc_root, "net/unix"), "header\n0: 02 00 00010000 0001 01 700 #{socket}\n")
      expect(supervisor.primary_processes).to have_key("120")
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "binds the primary, client and service tree without including the separate SDK server" do
      records = supervisor.primary_processes
      expect(records.keys).to match_array(%w[120 125 130 140 141 150 151])
      owner = records.fetch("130").fetch("supervisor")
      expect(owner.fetch("controller").fetch("pid")).to eq(120)
      expect(owner.fetch("client").fetch("pid")).to eq(125)
      expect(owner.fetch("socket_label")).to eq("overmind-source-fixture")
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "recognizes the complete fixed primary profile and refuses changed or additional arguments" do
      args = sdk_args("Procfile.primary")
      args[-1] = supervisor.primary_socket
      cmdline(120, args)
      expect(supervisor.primary_processes).to have_key("120")
      [ args + [ "--daemonize" ], args.map { |arg| arg == "45" ? "60" : arg }, primary_args.map { |arg|
        arg.end_with?("Procfile.primary") ? "other" : arg
      } ].each do |changed|
        cmdline(120, changed)
        expect { supervisor.primary_processes }.to raise_error(error, /unknown live primary controller/)
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "checks both SDK profiles against their kernel socket and rejects any option drift" do
      process(180, 1, sdk_args, cwd: source, comm: "overmind", exe: "overmind")
      expect(supervisor).to receive(:verify_supervisor_socket).with(File.join(generation, "overmind.sock"), 180).twice
      %w[Procfile Procfile.startup].each do |name|
        cmdline(180, sdk_args(name))
        expect(supervisor.primary_processes).not_to have_key("180")
      end
      [ sdk_args - [ "--no-port" ], sdk_args + %w[--port 4000], sdk_args.map { |arg| arg == "45" ? "30" : arg } ].each do |changed|
        cmdline(180, changed)
        expect { supervisor.primary_processes }.to raise_error(error, /unknown live primary controller/)
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "rejects missing kernel evidence, a nonregular Procfile and duplicate controllers" do
      File.unlink(path(120, "fd/3"))
      expect { supervisor.primary_processes }.to raise_error(error, /kernel socket/)
      File.symlink("socket:[700]", path(120, "fd/3"))
      primary = File.join(generation, "Procfile.primary")
      File.unlink(primary)
      Dir.mkdir(primary)
      expect { supervisor.primary_processes }.to raise_error(error, /ambiguous/)
      Dir.rmdir(primary)
      File.write(primary, "web: bin/dev-web\njobs: bin/jobs\n")
      process(121, 1, primary_args, cwd: source, comm: "overmind", exe: "overmind")
      expect { supervisor.primary_processes }.to raise_error(error, /ambiguous/)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015
    it "rechecks the recorded command after inspecting panes" do
      allow(self).to receive(:on_panes).and_return(-> { cmdline(120, primary_args + [ "--extra" ]) })
      expect { supervisor.primary_processes }.to raise_error(error, /controller changed/)
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
  it "checks listener ownership before requesting the local health endpoint" do
    process(102, 1, %w[ruby], cwd: target)
    FileUtils.mkdir_p(File.join(proc_root, "net"))
    File.write(File.join(proc_root, "net/tcp"), "header\n0: 0100007F:0BB8 00000000:0000 0A 0:0 0:0 0 1001 0 111\n")
    allow(Net::HTTP).to receive(:start)
    expect { supervisor.send(:verify_target_health, 102) }.to raise_error(error, /listener/)
    expect(Net::HTTP).not_to have_received(:start)
    File.symlink("socket:[111]", path(102, "fd/7"))
    http = instance_double(Net::HTTP)
    allow(Net::HTTP).to receive(:start).with("127.0.0.1", 3000, nil, hash_including(read_timeout: 5)).and_yield(http)
    expect(http).to receive(:request).with(have_attributes(path: "/up")).and_yield(instance_double(Net::HTTPResponse, code: "503"))
    expect { supervisor.send(:verify_target_health, 102) }.to raise_error(error, /health failed/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
  it "verifies the actual Unix socket peer" do
    socket = File.join(root, "control.sock")
    UNIXServer.open(socket) do
      expect { supervisor.verify_supervisor_socket(socket, Process.pid) }.not_to raise_error
      expect { supervisor.verify_supervisor_socket(socket, Process.pid + 1) }.to raise_error(error, /another process/)
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "requires the original process to exit and checks for a replacement runtime" do
    process(130, 1, %w[sh])
    original = { "primary_processes" => { "130" => { "pid" => 130, "start_ticks" => 1300 } }, "old" => {} }
    expect { supervisor.verify_absence(original) }.to raise_error(error, /old primary services/)
    File.write(path(130, "stat"), File.read(path(130, "stat")).sub("1300", "1301"))
    expect(supervisor.verify_absence(original)).to be(true)
    cmdline(130, %w[ruby bin/rails server])
    expect { supervisor.verify_absence(original) }.to raise_error(error, /old primary runtime/)
    FileUtils.remove_entry(File.dirname(path(130, "stat")))
    expect(supervisor.verify_absence(original)).to be(true)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
  it "requires a detached supervisor that still owns the socket after the peer check" do
    process(400, 1, %w[overmind start], cwd: target, comm: "overmind", exe: "overmind")
    allow(Process).to receive(:getsid).with(0).and_return(100)
    allow(Process).to receive(:getsid).with(400).and_return(100, 400)
    expect { supervisor.send(:detached_supervisor, target) }.to raise_error(error, /not detached/)
    replace_supervisor = false
    expect(supervisor).to receive(:verify_supervisor_socket).with(File.join(target, ".overmind.sock"), 400).twice do
      File.write(path(400, "stat"), File.read(path(400, "stat")).sub("4000", "4001")) if replace_supervisor
    end
    expect(supervisor.send(:detached_supervisor, target)).to eq("pid" => 400, "start_ticks" => 4000, "session" => 400)
    replace_supervisor = true
    expect { supervisor.send(:detached_supervisor, target) }.to raise_error(error, /identity changed/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-016
  it "only inspects working directories for potential runtime owners" do
    process(101, 1, %w[/sbin/init], cwd: target)
    expect(supervisor.runtime_present?(target)).to be(false)
    cmdline(101, %w[ruby bin/temporal_worker])
    expect(supervisor.runtime_present?(target)).to be(true)
  end

  context "with a target supervisor" do
    let(:pin) { "PAID_EXECUTOR_REVISION=#{state.fetch('revision')}\0" }
    let(:status) { "/usr/bin/tmux\nPROCESS PID STATUS\nweb 100 running\njobs 200 running\n" }

    before do
      FileUtils.mkdir_p(state.fetch("readiness"))
      File.write(File.join(target, "Procfile.dev"), "web: bin/dev-web\njobs: bin/jobs\n")
      Paid::WorkerAdmission.write_json(File.join(state.fetch("readiness"), "paid-worker-ready-jobs"),
        revision: state.fetch("revision"), pid: 201)
      process(100, 1, %w[sh], cwd: target)
      process(101, 100, %w[bash bin/dev-web], cwd: target)
      process(102, 101, [ "puma 8.1.2" ], cwd: target, exe: "ruby")
      process(200, 1, %w[sh], cwd: target)
      process(201, 200, %w[bin/jobs], cwd: target)
      [ 100, 101, 102, 200, 201 ].each { |pid| File.binwrite(path(pid, "environ"), pin) }
      allow(supervisor).to receive_messages(overmind_status: status, detached_supervisor: { "pid" => 400 })
      allow(supervisor).to receive(:verify_target_health).and_raise(error, "listener")
      allow(supervisor).to receive(:verify_target_health).with(102).and_return(true)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
    it "captures the running primary tree and refuses incomplete or ambiguous status" do
      allow(supervisor).to receive(:overmind_status).and_return(status)
      expect(supervisor.primary_processes.keys).to match_array(%w[100 101 102 200 201])
      allow(supervisor).to receive(:overmind_status).and_return(status.sub("jobs 200 running", "jobs 200 dead"))
      expect { supervisor.target_services(state, {}) }.to raise_error(error)
      allow(supervisor).to receive(:overmind_status).and_return(status + "web 101 running\n")
      expect { supervisor.primary_processes }.to raise_error(error)
      allow(supervisor).to receive(:overmind_status).and_return("unexpected\n" + status)
      expect { supervisor.primary_processes }.to raise_error(error, /status format/)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
    it "requires a single healthy pinned descendant and a pinned GoodJob process" do
      expect(supervisor.target_services(state, target_service_workers).fetch("web")).to eq("pid" => 102, "start_ticks" => 1020)
      allow(supervisor).to receive(:verify_target_health).with(101).and_return(true)
      expect { supervisor.target_services(state, target_service_workers) }.to raise_error(error, /web process ownership/)
      File.write(path(201, "environ"), "PAID_EXECUTOR_REVISION=wrong")
      expect { supervisor.target_services(state, target_service_workers) }.to raise_error(error, /assertion/)
    end

    def target_service_workers
      @target_service_workers ||= target_workers
    end

    def target_workers(agent_parent: 300, poll_parent: 400)
      File.open(File.join(target, "Procfile.dev"), "a") do |file|
        file.puts("worker_agent: bin/dev-temporal-worker", "worker_poll: bin/dev-temporal-worker")
      end
      worker_status = status + "worker_agent 300 running\nworker_poll 400 running\n"
      [ 300, 400 ].each { |pid| process(pid, 1, %w[sh], cwd: target) }
      workers = { "agent" => [ 301, agent_parent ], "poll" => [ 302, poll_parent ] }.to_h do |role, (pid, parent)|
        process(pid, parent, [ "ruby", "bin/temporal_worker", "--mode=#{role}" ], cwd: target, exe: "ruby")
        File.binwrite(path(pid, "environ"), pin)
        [ role, { "pid" => pid, "process_start_ticks" => pid * 10, "workspace" => target, "revision" => state.fetch("revision"),
                  "service_identity" => "b" * 64, "profiles" => { role => {} }, "slot_pool" => {} } ]
      end
      state["old"] = workers.transform_values(&:dup)
      allow(supervisor).to receive_messages(overmind_status: worker_status, snapshot: workers, check_source: nil)
      workers
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
    it "rejects a worker orphaned outside its supervisor pane" do
      target_workers(agent_parent: 1)
      expect { supervisor.verify_target(state) }.to raise_error(error, /supervisor role/)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
    it "rejects workers started under each other's supervisor panes" do
      target_workers(agent_parent: 400, poll_parent: 300)
      expect { supervisor.verify_target(state) }.to raise_error(error, /supervisor role/)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
    it "rejects a supervised worker with a different start time from readiness" do
      workers = target_workers
      workers.fetch("agent")["process_start_ticks"] += 1
      expect { supervisor.verify_target(state) }.to raise_error(error, /identity changed/)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
    it "checks the target workers, service identity, capacity and pin together with the live services" do
      workers = target_workers
      expect(supervisor.verify_target(state)).to include("workers" => workers, "jobs" => { "pid" => 201, "start_ticks" => 2010 })
      workers.fetch("agent")["profiles"] = {}
      expect { supervisor.verify_target(state) }.to raise_error(error, /capacity changed/)
      workers.fetch("agent")["profiles"] = state.dig("old", "agent", "profiles")
      File.write(path(301, "environ"), "PAID_EXECUTOR_REVISION=wrong")
      expect { supervisor.verify_target(state) }.to raise_error(error, /assertion/)
      File.write(path(301, "environ"), pin)
      File.write(path(301, "stat"), File.read(path(301, "stat")).sub("3010", "3011"))
      expect { supervisor.verify_target(state) }.to raise_error(error, /identity changed/)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
    it "refuses a process that changes identity during the web health probe" do
      allow(supervisor).to receive(:verify_target_health).with(102) do
        File.write(path(102, "stat"), File.read(path(102, "stat")).sub("1020", "1021"))
      end
      expect { supervisor.target_services(state, target_service_workers) }.to raise_error(error, /identity changed/)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
    it "only accepts an erased Ruby environment under the exact pinned launcher" do
      [ "", "\0puma\0" ].each do |environment|
        File.binwrite(path(102, "environ"), environment)
        expect(supervisor.target_services(state, target_service_workers).fetch("web").fetch("pid")).to eq(102)
      end
      [ "OTHER=value", "PAID_EXECUTOR_REVISION=wrong", pin + pin ].each do |environment|
        File.binwrite(path(102, "environ"), environment)
        expect { supervisor.target_services(state, target_service_workers) }.to raise_error(error, /web process ownership/)
      end
      File.write(path(102, "environ"), "")
      cmdline(101, %w[bash foreign-script])
      expect { supervisor.target_services(state, target_service_workers) }.to raise_error(error, /web process ownership/)
      cmdline(101, %w[bash bin/dev-web])
      File.write(path(101, "environ"), "PAID_EXECUTOR_REVISION=wrong")
      expect { supervisor.target_services(state, target_service_workers) }.to raise_error(error, /web process ownership/)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-017
    it "rejects a changed parent or child during launcher verification" do
      File.write(path(102, "environ"), "")
      [ 101, 102 ].each do |pid|
        allow(supervisor).to receive(:process_record).and_wrap_original do |method, directory|
          record = method.call(directory)
          record["start_ticks"] += 1 if directory == File.dirname(path(pid, "stat"))
          record
        end
        snapshot = { 101 => { "parent" => 100, "start_ticks" => 1010 }, 102 => { "parent" => 101, "start_ticks" => 1020 } }
        expect { supervisor.send(:verify_web_pin, 102, state, snapshot) }.to raise_error(error, /identity changed/)
      end
    end
  end
end
