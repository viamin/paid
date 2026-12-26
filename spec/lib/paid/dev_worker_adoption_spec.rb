# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../bin/lib/dev_worker_adoption"

RSpec.describe Paid::DevWorkerAdoption do
  let(:root) { Dir.mktmpdir("worker-adoption") }
  let(:directory) { File.join(root, "tmp/dev-worker-generations") }
  let(:source) { File.join(directory, "fixture/source") }
  let(:marker) { File.join(root, "paid-worker-ready-jobs") }
  let(:revision) { git("rev-parse", "HEAD", cwd: source) }
  let(:state) do
    { "phase" => "adopted", "target" => revision, "source" => source, "new_readiness" => File.dirname(source) }
  end
  let(:adoption) { described_class.new(root, root, timeout: 0.01) }
  let(:error) { Paid::WorkerAdmission::AdmissionError }

  before do
    FileUtils.mkdir_p(File.join(source, "bin"), mode: 0o700)
    File.write(File.join(source, "bin/jobs"), "sleep 300\n")
    git("init", "-q", cwd: source)
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", "commit", "--allow-empty", "-qm", "base", cwd: source)
    git("add", "bin/jobs", cwd: source)
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", "commit", "-qm", "fixture", cwd: source)
  end

  after { FileUtils.remove_entry(root) }

  def journal = File.join(directory, "current.json")

  def git(*arguments, cwd: root)
    env = ENV.keys.grep(/\AGIT_/).to_h { |key| [ key, nil ] }
    output, errors, status = Open3.capture3(env, "git", "-C", cwd, *arguments)
    raise errors unless status.success?

    output.strip
  end

  def stop_worker
    return if Process.waitpid(pid, Process::WNOHANG)

    Process.kill("TERM", pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end

  def publish
    Paid::WorkerAdmission.write_json(marker, payload)
  end

  context "with a live GoodJob process" do
    let(:pid) do
      Process.spawn({ "RUBYOPT" => nil }, RbConfig.ruby, "bin/jobs", chdir: source, out: File::NULL, err: File::NULL)
    end
    let(:payload) do
      {
        "pid" => pid, "revision" => revision, "heartbeat_at" => Time.now.utc.iso8601(6),
        "good_job_source" => {
          "protocol" => 1, "process_start" => Paid::WorkerAdmission.start_ticks(pid).to_s,
          "source" => source, "receipt_digest" => "d" * 64,
          "boot_id" => File.read("/proc/sys/kernel/random/boot_id").strip,
          "deployment_revision" => "development:#{revision}:#{Digest::SHA256.hexdigest("")}"
        }
      }
    end

    before do
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until File.binread("/proc/#{pid}/cmdline").split("\0").include?("bin/jobs")
        raise "fixture worker not ready" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep 0.01
      end
      publish
    end

    after { stop_worker }

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
    it "records the live source and receipt without stopping the worker" do
      expect(adoption.adopt(state)).to be(true)
      receipt = JSON.parse(File.read(journal)).fetch("good_job_adoption")
      expect(receipt).to include("status" => "adopted", "receipt_digest" => "d" * 64, "target" => revision)
      expect(Process.waitpid(pid, Process::WNOHANG)).to be_nil
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
    it "leaves a legacy worker pending and running" do
      payload.delete("good_job_source")
      publish
      expect(adoption.adopt(state)).to be(false)
      expect(state.dig("good_job_adoption", "status")).to eq("legacy_worker")
      expect(Process.waitpid(pid, Process::WNOHANG)).to be_nil
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
    it "rejects stale, future, reused and changed process identities" do
      heartbeat = payload.fetch("heartbeat_at")
      [ -91, 30 ].each do |offset|
        payload["heartbeat_at"] = (Time.now.utc + offset).iso8601
        publish
        expect(adoption.observe(state)).to eq([ "awaiting_readiness", nil ])
      end
      payload["heartbeat_at"] = heartbeat
      payload.fetch("good_job_source")["process_start"] = "0"
      publish
      expect(adoption.observe(state)).to eq([ "awaiting_readiness", nil ])
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
    it "retains the original receipt across timeout and rejects a change in the same process" do
      payload["revision"] = "b" * 40
      publish
      expect(adoption.adopt(state)).to be(false)
      expect(state.fetch("good_job_adoption")).to include("status" => "awaiting_source", "receipt_digest" => "d" * 64)
      payload["revision"] = revision
      payload.fetch("good_job_source")["receipt_digest"] = "e" * 64
      publish
      expect(adoption.adopt(state)).to be(false)
      expect(state.fetch("good_job_adoption")).to include("status" => "database_or_limits_changed", "receipt_digest" => "d" * 64)
      expect(state.fetch("phase")).to eq("adopted")
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
    it "allows a fresh worker to establish its own receipt baseline" do
      state["good_job_adoption"] = { "receipt_digest" => "e" * 64, "process" => "1:0:stale-boot" }
      expect(adoption.adopt(state)).to be(true)
      expect(state.dig("good_job_adoption", "receipt_digest")).to eq("d" * 64)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
    it "does not accept a changed source or a departed worker" do
      File.write(File.join(source, "bin/jobs"), "changed\n")
      expect(adoption.observe(state)).to eq([ "awaiting_readiness", nil ])
      git("restore", "bin/jobs", cwd: source)
      stop_worker
      expect(adoption.observe(state)).to eq([ "awaiting_readiness", nil ])
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
  it "keeps missing readiness pending without losing a pinned receipt" do
    state["good_job_adoption"] = { "receipt_digest" => "e" * 64, "process" => "1:0:stale-boot" }
    expect(adoption.adopt(state)).to be(false)
    expect(state.fetch("good_job_adoption")).to include("status" => "awaiting_readiness", "receipt_digest" => "e" * 64)
  end

  context "when advancing the primary checkout" do
    before do
      git("init", "-q")
      File.write(File.join(root, ".git/info/exclude"), "tmp/\n")
      git("fetch", "-q", source, "HEAD")
      git("checkout", "-q", "--detach", "FETCH_HEAD^")
      allow(adoption).to receive(:snapshot).and_return("poll" => { "revision" => revision, "workspace" => source,
        "deployment_revision" => "development:#{revision}:#{Digest::SHA256.hexdigest("")}" })
      allow(adoption).to receive(:command).and_call_original
      allow(adoption).to receive(:command).with("bin/rails", "prompts:sync_defaults", timeout: 60).and_return("")
      allow(adoption).to receive(:command).with("overmind", "restart", "--socket", anything, "web").and_return("")
      allow(adoption).to receive(:command).with("overmind", "status", "--socket", anything, timeout: 5)
        .and_return("PROCESS PID STATUS\nweb 42 running\n")
      state["good_job_adoption"] = { "status" => "adopted", "target" => revision }
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008 DEVELOPMENT-ENVIRONMENT-UPDATE-021
    it "fast-forwards before syncing defaults and restarts only web" do
      adoption.update_primary(state)
      expect(git("rev-parse", "HEAD")).to eq(revision)
      expect(adoption).to have_received(:command).with("bin/rails", "prompts:sync_defaults", timeout: 60)
      expect(adoption).to have_received(:command).with("overmind", "restart", "--socket", anything, "web")
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    it "preserves edits made while workers were draining" do
      File.write(File.join(root, "local.rb"), "pending")
      head = git("rev-parse", "HEAD")
      expect { adoption.update_primary(state) }.to raise_error(error, /preserve edits/)
      expect(git("rev-parse", "HEAD")).to eq(head)
      expect(File.read(File.join(root, "local.rb"))).to eq("pending")
      expect(adoption).not_to have_received(:command).with("overmind", "restart", "--socket", anything, "web")
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
    it "refuses a pending GoodJob receipt or an unexpected Temporal revision" do
      state.fetch("good_job_adoption")["status"] = "awaiting_source"
      expect { adoption.update_primary(state) }.to raise_error(error, /GoodJob/)
      state.fetch("good_job_adoption")["status"] = "adopted"
      allow(adoption).to receive(:snapshot).and_return("poll" => { "revision" => "b" * 40 })
      expect { adoption.update_primary(state) }.to raise_error(error, /revision changed/)
    end
  end
end
