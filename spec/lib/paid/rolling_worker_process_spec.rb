# frozen_string_literal: true

require "rspec"
require "open3"
require "tmpdir"
require_relative "../../../bin/lib/rolling_worker_handoff"
require_relative "../../../bin/lib/worker_admission_slot_supplier"

RSpec.describe "Rolling worker processes" do # rubocop:disable RSpec/DescribeClass
  let(:root) { Dir.mktmpdir("rolling-process") }
  let(:children) { [] }
  let(:old) { paths("old") }
  let(:replacement) { paths("new") }
  let(:error) { Paid::WorkerAdmission::AdmissionError }
  let(:hold_both) { false }

  def workspace(name) = File.join(root, name)
  def paths(name) = Paid::WorkerAdmission::RollingWorkerHandoff.readiness_paths(workspace(name))
  def journal = Paid::WorkerAdmission.read_json(File.join(root, "state/handoff.json"), private_file: true)
  def release(name = "release") = FileUtils.touch(File.join(workspace("old"), name))
  def deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5

  def git(directory, *args)
    env = ENV.keys.grep(/\AGIT_/).to_h { |name| [ name, nil ] }
    output, errors, status = Open3.capture3(env, "git", "-C", directory, *args)
    raise errors unless status.success?

    output.strip
  end

  def checkout(name)
    directory = workspace(name)
    FileUtils.mkdir_p(File.join(directory, "bin"))
    FileUtils.cp(File.expand_path("../../fixtures/rolling_worker.rb", __dir__), File.join(directory, "bin/temporal_worker"))
    File.write(File.join(directory, ".gitignore"), "paid-worker-ready-*\nrelease*\n")
    git(directory, "init", "-q")
    git(directory, "config", "core.hooksPath", File.join(directory, ".git/hooks"))
    git(directory, "add", ".gitignore", "bin/temporal_worker")
    git(directory, "-c", "user.email=fixture@example.invalid", "-c", "user.name=Fixture", "commit", "-qm", "test: worker fixture")
    git(directory, "rev-parse", "HEAD")
  end

  def start_worker(name, role, marker, revision)
    profiles = { role => Paid::WorkerAdmission::PROFILE_FIELDS.to_h { |key| [ key, 2 ] } }
    identity = Paid::WorkerAdmission.slot_pool_identity(directory: root, profiles:)
    environment = { "RUBYOPT" => nil, "RUBYLIB" => nil, "TEMPORAL_WORKER_MODE" => role, "REVISION" => revision,
                    "ADMISSION_LIBRARY" => File.expand_path("../../../bin/lib/worker_admission_drain.rb", __dir__),
                    "MARKER" => marker, "POOL" => root, "POOL_IDENTITY" => JSON.generate(identity),
                    "GENERATION" => name, "HOLD_BOTH" => hold_both ? "1" : "0" }
    pid = Process.spawn(environment, RbConfig.ruby, "bin/temporal_worker", chdir: workspace(name))
    children << Process.detach(pid)
  end

  def start_cohorts
    %w[old new].each do |name|
      revision = checkout(name)
      paths(name).each { |role, marker| start_worker(name, role, marker, revision) }
    end
    limit = deadline
    until (old.values + replacement.values).all? { |marker| File.exist?(marker) }
      raise "fixture worker failed to publish readiness" unless children.all?(&:alive?) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < limit

      sleep 0.01
    end
  end

  def handoff(seconds)
    script = File.expand_path("../../../bin/dev-roll-workers", __dir__)
    output, errors, status = Open3.capture3(RbConfig.ruby, script, "--old-readiness-directory", workspace("old"),
      "--new-readiness-directory", workspace("new"), "--state-directory", File.join(root, "state"),
      "--compatible-workflows", "--timeout", seconds.to_s)
    expect([ 0, 2 ]).to include(status.exitstatus), errors
    JSON.parse(output).fetch("status")
  end

  def expect_retired
    children.first(2).each do |worker|
      expect(worker.join(2)).to be_a(Thread)
      expect(worker.value.termsig).to eq(Signal.list.fetch("TERM"))
    end
    expect(children.last(2)).to all(be_alive)
    expect(journal.fetch("phase")).to eq("complete")
  end

  after do
    children.each do |worker|
      Process.kill("TERM", worker.pid) if worker.alive?
      worker.join(5)
    rescue Errno::ESRCH
      next
    end
    FileUtils.remove_entry(root)
  end

  # @spec TEMPORAL-ORCHESTRATION-028
  it "rejects a dirty boot even when the worktree is clean and a dirty worktree even after a clean boot" do
    revision = checkout("new")
    worker = { "workspace" => workspace("new"), "revision" => revision, "deployment_revision" => "dirty-boot" }
    identity = Paid::WorkerAdmission::RollingWorkerIdentity
    expect { identity.send(:check_source, worker, deadline) }.to raise_error(error, /clean, fixed revision/)
    worker["deployment_revision"] = "development:#{revision}:#{Digest::SHA256.hexdigest('')}"
    expect { identity.send(:check_source, worker, deadline) }.not_to raise_error
    File.write(File.join(workspace("new"), "bin/temporal_worker"), "changed")
    expect { identity.send(:check_source, worker, deadline) }.to raise_error(error, /clean, fixed revision/)
  end

  # @spec TEMPORAL-ORCHESTRATION-028
  it "waits for actual admission release before pidfd retirement of the original cohort" do
    start_cohorts
    expect(handoff(1)).to eq("draining")
    expect(children).to all(be_alive)
    release
    expect(handoff(3)).to eq("complete")
    expect_retired
  end

  context "with a replaced gate" do
    before do
      start_cohorts
      raise "fixture did not retain the original cohort" unless handoff(1) == "draining"
      gate = Paid::WorkerAdmission.lock_path(old.fetch("poll"))
      File.rename(gate, "#{gate}.held")
      File.open(gate, File::WRONLY | File::CREAT | File::EXCL, 0o600, &:close)
    end

    # @spec TEMPORAL-ORCHESTRATION-028
    it "preserves the original workers and their occupied lease while replacement admission stays open" do
      before = journal.fetch("old")
      expect(handoff(3)).to eq("draining")
      expect(children).to all(be_alive)
      replacement.each_value { |marker| expect(File).not_to exist(Paid::WorkerAdmission.request_path(marker)) }
      File.open(File.join(root, "agent-activity-0.lock"), "r+") do |lease|
        expect(lease.flock(File::LOCK_EX | File::LOCK_NB)).to be(false)
      end
      expect(journal).to include("phase" => "draining", "old" => before)
    end

    context "when both workers occupy their original gates" do
      let(:hold_both) { true }

      # @spec TEMPORAL-ORCHESTRATION-028
      it "observes the deleted shared lock through fdinfo until the final permit is released" do
        expect(handoff(3)).to eq("draining")
        File.unlink("#{Paid::WorkerAdmission.lock_path(old.fetch('poll'))}.held")
        release("release-agent")
        expect(handoff(2)).to eq("draining")
        expect(children).to all(be_alive)
        release
        expect(handoff(3)).to eq("complete")
        expect_retired
        expect(journal.fetch("gate_recovery")).to include("method" => "linux_fdinfo_flocks")
      end
    end
  end
end
