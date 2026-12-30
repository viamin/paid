# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "open3"
require "rbconfig"
require_relative "../../../bin/lib/worker_admission_cohort"

RSpec.describe Paid::WorkerAdmission do # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-009
  let(:root) { Dir.mktmpdir("cohort") }
  let(:workspace) { File.join(root, "workspace") }
  let(:proc_root) { File.join(root, "proc") }
  let(:cohort) { described_class::Cohort.new(workspace, proc_root: proc_root) }
  let(:status) { "PROCESS PID STATUS\nweb 99 running\nworker_poll 10 running\nworker_agent 20 running\n" }
  let(:expected) { { "poll" => { "pid" => 12, "start_ticks" => 102 }, "agent" => { "pid" => 21, "start_ticks" => 201 } } }
  let(:both) { %w[agent poll].to_h { |role| [ role, expected.fetch("poll") ] } }

  def error = described_class::AdmissionError

  before do
    FileUtils.mkdir_p(workspace)
    process_record(10, 1, 100)
    process_record(11, 10, 101)
    process_record(12, 11, 102, arguments: %w[ruby bin/temporal_worker --mode=poll])
    process_record(20, 1, 200)
    process_record(21, 20, 201, arguments: %w[ruby bin/temporal_worker --mode=agent])
  end

  after { FileUtils.remove_entry(root) }

  def process_record(pid, parent, ticks, arguments: [ "sh" ], mode: nil, cwd: workspace)
    directory = File.join(proc_root, pid.to_s)
    FileUtils.mkdir_p(directory)
    fields = [ "S", parent, *Array.new(17, 0), ticks ]
    File.write(File.join(directory, "stat"), "#{pid} (name (with) spaces) #{fields.join(' ')}")
    File.binwrite(File.join(directory, "cmdline"), arguments.join("\0") + "\0")
    File.binwrite(File.join(directory, "environ"), mode ? "TEMPORAL_WORKER_MODE=#{mode}\0" : "")
    link = File.join(directory, "cwd")
    File.unlink(link) if File.symlink?(link)
    File.symlink(cwd, link)
  end

  it "resolves nested wrapper descendants and ignores unrelated status rows" do
    process_record(11, 10, 101, arguments: %w[bash bin/dev-temporal-worker --mode=poll])
    process_record(12, 11, 102, arguments: %w[ruby --crash-report=log/crashes/temporal-poll-%p.log bin/temporal_worker --mode=poll], mode: "poll")
    expect(cohort.discover(status)).to eq(expected)
  end

  it "coalesces the default both-mode worker under one supervisor" do
    FileUtils.remove_entry(File.join(proc_root, "21"))
    process_record(12, 11, 102, arguments: %w[ruby bin/temporal_worker])
    expect(cohort.discover("PROCESS PID STATUS\nworker_poll 10 running\n")).to eq(both)
  end

  it "accepts a single absolute tmux preamble" do
    expect(cohort.discover("/usr/bin/tmux\n#{status}")).to eq(expected)
  end

  it "rejects unknown and repeated preambles and dead workers" do
    [ "warning\n", "/usr/bin/other\n", "/usr/bin/tmux\n/usr/bin/tmux\n" ].each do |prefix|
      expect { cohort.discover(prefix + status) }.to raise_error(error)
    end
    expect { cohort.discover("/usr/bin/tmux\n" + status.sub("10 running", "10 dead")) }.to raise_error(error)
  end

  it "matches the actual Ruby readiness producer for default and explicit both launches" do
    source = <<~RUBY
      $PROGRAM_NAME = "bin/temporal_worker"
      Paid::TemporalWorkerConfig.bind_launch_mode!(ARGV, ENV)
      print Paid::WorkerReadiness.default_file_name
    RUBY
    [ [ [], nil ], [ [ "--mode=both" ], "both" ] ].each do |arguments, mode|
      name, result = Open3.capture2e({ "TEMPORAL_WORKER_MODE" => mode }, RbConfig.ruby, "-Ilib",
        "-ractive_support/core_ext/object/blank", "-rpaid/temporal_worker_config", "-rpaid/worker_readiness", "-e", source, "--", *arguments)
      expect(result).to be_success, name
      expect(name).to eq("paid-worker-ready-temporal_worker-both")
      location = File.join(root, name)
      FileUtils.touch(location)
      expect(cohort.readiness_paths(both, root)).to eq("agent" => location, "poll" => location)
      File.unlink(location)
    end
  end

  it "rejects a legacy unsuffixed both marker even when the canonical marker exists" do
    FileUtils.touch(File.join(root, "paid-worker-ready-temporal_worker"))
    FileUtils.touch(File.join(root, "paid-worker-ready-temporal_worker-both"))
    expect { cohort.readiness_paths(both, root) }.to raise_error(error)
  end

  it "rejects conflicting launch mode and environment" do
    process_record(12, 11, 102, arguments: %w[ruby bin/temporal_worker --mode=poll], mode: "agent")
    expect { cohort.discover(status) }.to raise_error(error)
  end

  it "rejects missing, malformed, dead and duplicate supervisor rows" do
    [ "", "unparseable success", status.sub("10 running", "10 dead"), status + "worker_poll 11 running\n" ].each do |input|
      expect { cohort.discover(input) }.to raise_error(error)
    end
  end

  it "rejects an uncovered same-workspace orphan" do
    process_record(30, 1, 300, arguments: %w[ruby bin/temporal_worker --mode=poll])
    expect { cohort.discover(status) }.to raise_error(error)
  end

  it "rejects unknown or ambiguous worker arguments" do
    [ %w[ruby bin/temporal_worker --mode=poll --unexpected], %w[ruby bin/temporal_worker bin/temporal_worker] ].each do |args|
      process_record(12, 11, 102, arguments: args)
      expect { cohort.discover(status) }.to raise_error(error)
    end
  end

  it "ignores an unrelated workspace but rejects a foreign descendant" do
    other = File.join(root, "other")
    Dir.mkdir(other)
    process_record(30, 1, 300, cwd: other, arguments: %w[ruby bin/temporal_worker --mode=poll])
    expect(cohort.discover(status)).to eq(expected)
    process_record(12, 11, 102, cwd: other, arguments: %w[ruby bin/temporal_worker --mode=poll])
    expect { cohort.discover(status) }.to raise_error(error)
  end

  it "uses the environment mode when no CLI mode is supplied" do
    process_record(12, 11, 102, arguments: %w[ruby bin/temporal_worker], mode: "poll")
    expect(cohort.discover(status)).to eq(expected)
  end

  it "requires stable supervisor and worker identities across both scans" do
    allow(cohort).to receive(:process_snapshot).and_wrap_original do |method, deadline|
      records = method.call(deadline)
      process_record(10, 1, 999)
      records
    end
    expect { cohort.discover(status) }.to raise_error(error, /cohort changed/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
  it "ignores an unrelated process that exits during the proc scan" do
    process_record(123, 1, 1230)
    allow(cohort).to receive(:process_record).and_call_original
    allow(cohort).to receive(:process_record).with(File.join(proc_root, "123")).and_raise(Errno::ESRCH)
    expect(cohort.discover(status)).to eq(expected)
  end

  it "bounds status and process metadata before interpreting them" do
    expect { cohort.discover(status + " " * 65_536) }.to raise_error(error, /bound/)
    File.binwrite(File.join(proc_root, "12/cmdline"), "x" * 131_073)
    expect { cohort.discover(status) }.to raise_error(error, /bound/)
  end

  it "requires an exact recorded set of four launch paths" do
    paths = cohort.readiness_paths(expected, root)
    base = File.join(root, "paid-worker-ready-temporal_worker")
    gates = paths.values + [ base, "#{base}-both" ]
    journal = File.join(workspace, "tmp/worker-admission.json")
    FileUtils.mkdir_p(File.dirname(journal))
    record = { protocol: 1, workspace: workspace, target_revision: "b" * 40, roles: paths, gates: gates }
    described_class.write_json(journal, record)
    expect(cohort.journal_context).to eq(target_revision: "b" * 40, readiness_directory: root, roles: paths)
    described_class.write_json(journal, record.merge(gates: paths.values))
    expect { cohort.journal_context }.to raise_error(error)
  end

  it "checks original process start times rather than numeric PIDs" do
    expect { cohort.original_cohort_gone(expected) }.to raise_error(error, /remains alive/)
    process_record(12, 11, 999)
    FileUtils.remove_entry(File.join(proc_root, "21"))
    expect(cohort.original_cohort_gone(expected)).to eq(gone: true)
  end

  it "refuses absence while a worker remains in the workspace" do
    expect { cohort.absent }.to raise_error(error)
    [ 12, 21 ].each { |pid| FileUtils.remove_entry(File.join(proc_root, pid.to_s)) }
    expect(cohort.absent).to eq(absent: true)
  end

  it "does not disclose raw arguments or environment when discovery fails" do
    process_record(12, 11, 102, arguments: %w[ruby bin/temporal_worker --mode=private-value])
    expect { cohort.discover(status) }.to raise_error(error) { |failure| expect(failure.message).not_to include("private-value") }
  end

  context "with an isolated Linux child" do
    let(:real_cohort) { described_class::Cohort.new(workspace) }
    let(:child) { Process.spawn("/bin/sleep", "30", chdir: workspace) }
    let(:identity) { real_cohort.controller_identity(child, Process.pid) }

    after do
      if Process.waitpid(child, Process::WNOHANG).nil?
        Process.kill("TERM", child)
        Process.wait(child)
      end
    rescue Errno::ECHILD, Errno::ESRCH
      nil
    end

    it "refuses a reused PID, wrong parent or foreign workspace without sending a signal" do
      %w[parent start_ticks].each do |field|
        wrong = identity.merge(field => identity.fetch(field) + 1)
        expect(real_cohort.reap_controller(wrong)).to eq(original_absent: true, wait_safe: false)
      end
      expect(described_class::Cohort.new(root).reap_controller(identity)).to eq(original_absent: true, wait_safe: false)
      expect(Process.waitpid(child, Process::WNOHANG)).to be_nil
    end

    it "signals the verified child through the pidfd and observes exit" do
      allow(IO).to receive(:select).and_wrap_original do |method, readers, writers, errors, timeout|
        method.call(readers, writers, errors, timeout == 5 ? 0 : timeout)
      end
      expect(real_cohort.reap_controller(identity)).to eq(original_absent: true, wait_safe: true)
      expect(Process.wait2(child).last.termsig).to eq(Signal.list.fetch("TERM"))
    end
  end
end
