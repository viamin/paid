# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"
require_relative "../../../bin/lib/dev_local_updates"

RSpec.describe Paid::DevLocalUpdates do # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024 DEVELOPMENT-ENVIRONMENT-UPDATE-025
  let(:root) { Dir.mktmpdir("local-updates") }
  let(:watcher) { described_class.new(root) }
  let(:status_path) { File.join(root, "tmp/dev-local-updates/status.json") }
  let(:journal_path) { File.join(root, "tmp/dev-worker-generations/current.json") }
  let(:source) { File.join(root, "snapshot-source") }
  let(:child) { instance_double(Process::Waiter, pid: 1234, alive?: true) }
  let(:signature) { "a" * 64 }
  let(:error) { described_class::Error }

  around do |example|
    previous = ENV.slice("RAILS_ENV", "PAID_EXECUTOR_REVISION")
    ENV["RAILS_ENV"] = "development"
    ENV.delete("PAID_EXECUTOR_REVISION")
    example.run
  ensure
    ENV.delete("RAILS_ENV")
    ENV.delete("PAID_EXECUTOR_REVISION")
    ENV.update(previous)
  end

  before do
    git("init", "-q", "-b", "main")
    FileUtils.mkdir_p(File.dirname(journal_path), mode: 0o700)
    allow(watcher).to receive_messages(signature: signature, launch: child)
  end

  after { FileUtils.remove_entry(root) }

  def git(*args, cwd: root)
    environment = ENV.keys.grep(/\AGIT_/).to_h { |name| [ name, nil ] }
    output, errors, status = Open3.capture3(environment, "git", "-C", cwd, *args)
    raise errors unless status.success?

    output.strip
  end

  def write_metadata(path, value)
    File.write(path, JSON.generate(value))
    File.chmod(0o600, path)
  end

  def adopt(fingerprint = signature, mode: nil)
    git("init", "-q", "-b", "main", source)
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", "commit", "-q", "--allow-empty", "-m", "test: snapshot", cwd: source)
    revision = git("rev-parse", "HEAD", cwd: source)
    write_metadata(journal_path, phase: "active", local_snapshot: true, target: revision, source: source,
      snapshot: { revision: revision, primary_signature: fingerprint, capture_mode: mode },
      good_job_adoption: { status: "adopted", target: revision })
    revision
  end

  def start_update
    watcher.configure(true)
    watcher.tick(0)
    watcher.tick(10)
  end

  def finish_update(result, time)
    allow(child).to receive_messages(alive?: false, value: instance_double(Process::Status, exitstatus: result))
    watcher.tick(time)
  end

  it "defaults off and requires development on main without an executor pin" do
    expect(watcher.status).to include("enabled" => false)
    watcher.tick(0)
    watcher.configure(true)
    expect(watcher.status).to include("enabled" => true)
    ENV["RAILS_ENV"] = "production"
    watcher.tick(20)
    expect(watcher.status).to include("enabled" => false)
    ENV["RAILS_ENV"] = "development"
    ENV["PAID_EXECUTOR_REVISION"] = "pinned"
    expect(watcher.status).to include("enabled" => false)
    ENV.delete("PAID_EXECUTOR_REVISION")
    git("checkout", "-qb", "feature")
    watcher.tick(30)
    expect(watcher.status).to include("status" => "deferred")
    expect(watcher).not_to have_received(:launch)
  end

  it "coalesces edits until ten seconds of quiet" do
    watcher.configure(true)
    watcher.tick(0)
    allow(watcher).to receive(:signature).and_return("b" * 64)
    watcher.tick(9)
    watcher.tick(18)
    expect(watcher).not_to have_received(:launch)
    watcher.tick(19)
    expect(watcher).to have_received(:launch).with("--snapshot")
    expect(watcher.status).to include("status" => "adopting", "updater_pid" => 1234)
  end

  it "retains edits arriving during the update for a later capture" do
    start_update
    allow(watcher).to receive(:signature).and_return("b" * 64)
    watcher.tick(11)
    adopt
    finish_update(0, 12)
    expect(watcher.status).to include("status" => "verified", "signature" => signature)
    watcher.tick(22)
    expect(watcher).to have_received(:launch).twice
  end

  it "suppresses verified unchanged source across watcher restarts" do
    start_update
    adopt
    finish_update(0, 11)
    replacement = described_class.new(root)
    allow(replacement).to receive(:signature).and_return(signature)
    allow(replacement).to receive(:launch)
    replacement.tick(100)
    replacement.tick(110)
    expect(replacement).not_to have_received(:launch)
    expect(replacement.status).to include("status" => "verified")
  end

  it "recognizes a clean adopted main and captures subsequent edits" do
    File.write(File.join(root, ".gitignore"), "tmp/\n")
    git("add", ".gitignore")
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", "commit", "-qm", "test: main")
    revision = git("rev-parse", "HEAD")
    source = File.join(root, "tmp/managed")
    git("worktree", "add", "--detach", source, revision)
    write_metadata(journal_path, phase: "active", target: revision, source: source,
      good_job_adoption: { status: "adopted", target: revision })
    allow(watcher).to receive(:signature).and_call_original
    start_update
    expect(watcher.status).to include("status" => "verified", "revision" => revision)
    expect(watcher).not_to have_received(:launch)
    File.write(File.join(root, ".gitignore"), "tmp/\nlog/\n")
    watcher.tick(20)
    watcher.tick(30)
    expect(watcher).to have_received(:launch).with("--snapshot").once
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-025
  it "verifies a watcher handoff that adopted integrated main" do
    File.write(File.join(root, ".gitignore"), "tmp/\n")
    git("add", ".gitignore")
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", "commit", "-qm", "test: main")
    revision = git("rev-parse", "HEAD")
    source = File.join(root, "tmp/managed")
    git("worktree", "add", "--detach", source, revision)
    allow(watcher).to receive(:signature).and_call_original
    start_update
    write_metadata(journal_path, phase: "active", target: revision, source: source,
      good_job_adoption: { status: "adopted", target: revision })
    finish_update(0, 11)
    expect(watcher.status).to include("status" => "verified", "revision" => revision)
  end

  it "backs off for five minutes on failure and thirty seconds on pending recovery" do
    start_update
    finish_update(1, 11)
    watcher.tick(310)
    expect(watcher).to have_received(:launch).once
    watcher.tick(311)
    expect(watcher).to have_received(:launch).twice
    finish_update(2, 312)
    watcher.tick(341)
    expect(watcher).to have_received(:launch).twice
    watcher.tick(342)
    expect(watcher).to have_received(:launch).exactly(3).times
  end

  it "disables future work without cancelling an admitted child" do
    start_update
    watcher.configure(false)
    watcher.tick(11)
    expect(watcher.status).to include("updater_pid" => 1234, "enabled" => false)
    finish_update(0, 12)
    watcher.tick(30)
    expect(watcher).to have_received(:launch).once
    expect(watcher.status).to include("status" => "disabled")
  end

  it "reports unsafe source without launching an updater" do
    watcher.configure(true)
    allow(watcher).to receive(:signature).and_raise(Paid::DevWorkerSnapshot::Error, "unsafe local snapshot path")
    watcher.tick(0)
    expect(watcher.status).to include("status" => "deferred", "reason" => "unsafe local snapshot path")
    expect(watcher).not_to have_received(:launch)
  end

  it "recovers the original signature even when new edits are unsafe" do
    watcher.configure(true)
    watcher.publish("pending", result: "pending", signature: "c" * 64, next_attempt_at: 0)
    write_metadata(journal_path, phase: "handoff", target: "original-commit")
    allow(watcher).to receive(:signature).and_raise(error, "unsafe new edits")
    watcher.tick(0)
    expect(watcher).to have_received(:launch).with("--recover")
    adopt("c" * 64)
    finish_update(0, 1)
    expect(watcher.status).to include("status" => "verified", "signature" => "c" * 64)
  end

  it "defers maintenance for explicit operator recovery" do
    watcher.configure(true)
    write_metadata(journal_path, phase: "maintenance")
    watcher.tick(0)
    watcher.tick(10)
    expect(watcher).not_to have_received(:launch)
    expect(watcher.status.fetch("reason")).to include("explicit operator recovery")
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008 DEVELOPMENT-ENVIRONMENT-UPDATE-025
  it "resumes a recorded automatic migration after the workers stop" do
    watcher.configure(true)
    write_metadata(journal_path, phase: "stopped", schema_update: { target: "b" * 40 })
    watcher.tick(0)
    expect(watcher).to have_received(:launch).with("--recover")
  end

  it "reports malformed settings without enabling the watcher" do
    git("config", "--local", "paid.autoLocalSnapshots", "invalid")
    watcher.tick(0)
    expect(watcher).not_to have_received(:launch)
    expect(JSON.parse(File.read(status_path))).to include("status" => "deferred")
    expect { watcher.status }.to raise_error(error, /setting is invalid/)
  end

  it "runs the real updater entry point in a separate session and handles completion" do
    executable = File.join(root, "bin/dev-update")
    FileUtils.mkdir_p(File.dirname(executable))
    File.write(executable, "#!/bin/sh\nprintf '%s %s' \"$1\" \"$DEV_UPDATE_TRIGGER_SOURCE\" > invoked\n")
    File.chmod(0o700, executable)
    allow(watcher).to receive(:launch).and_call_original
    start_update
    expect(watcher.child.join(5)).not_to be_nil
    adopt
    watcher.tick(11)
    expect(File.read(File.join(root, "invoked"))).to eq("--snapshot local_source_watcher")
    expect(watcher.status).to include("status" => "verified")
  end

  it "excludes a second watcher and reports its live lock separately from the last result" do
    expect(watcher.status).to include("watcher_running" => false)
    watcher.with_lock do
      expect(watcher.status).to include("watcher_running" => true)
      expect { described_class.new(root).with_lock { } }.to raise_error(Errno::EWOULDBLOCK)
    end
    expect(watcher.status).to include("watcher_running" => false)
  end

  it "does not treat a successful exit without adoption evidence as verified" do
    start_update
    finish_update(0, 11)
    expect(watcher.status).to include("status" => "deferred")
  end

  it "records the captured signature instead of the observed one" do
    start_update
    adopt("b" * 64)
    finish_update(0, 11)
    expect(watcher.status).to include("signature" => "b" * 64)
  end

  it "rechecks the active target after a manual rollback" do
    watcher.configure(true)
    watcher.publish("verified", result: "verified", signature: signature, revision: "a" * 40)
    adopt("d" * 64)
    watcher.tick(0)
    watcher.tick(10)
    expect(watcher).to have_received(:launch).once
  end

  it "does not recover an unrelated active target from a pending observation" do
    watcher.configure(true)
    watcher.publish("pending", result: "pending", signature: "f" * 64, next_attempt_at: 0)
    adopt("e" * 64)
    watcher.tick(0)
    watcher.tick(10)
    expect(watcher).to have_received(:launch).with("--snapshot")
  end

  it "allows disabling after corrupt status metadata" do
    watcher.configure(true)
    File.write(status_path, "{broken", perm: 0o600)
    replacement = described_class.new(root)
    replacement.configure(false)
    expect(replacement.status).to include("enabled" => false, "status" => "deferred")
  end

  it "fails closed on malformed delays and GoodJob metadata" do
    watcher.configure(true)
    [ "tomorrow", true, 10**1000, -1 ].each do |delay|
      write_metadata(status_path, next_attempt_at: delay)
      replacement = described_class.new(root)
      replacement.tick(0)
      expect(replacement.status).to include("status" => "deferred")
    end
    File.write(status_path, '{"next_attempt_at":NaN}')
    expect(described_class.new(root).status).to include("status" => "deferred")
    write_metadata(journal_path, phase: "active", good_job_adoption: "broken")
    watcher.tick(0)
    expect(watcher.status.fetch("reason")).to include("malformed GoodJob")
    expect(watcher).not_to have_received(:launch)
  end

  it "refuses partial pinned snapshots as full-workspace evidence" do
    start_update
    adopt(mode: "commit")
    finish_update(0, 11)
    expect(watcher.status).to include("status" => "deferred")
  end

  it "invalidates cached verification when the snapshot source changes" do
    watcher.configure(true)
    revision = adopt
    watcher.publish("verified", result: "verified", signature: signature, revision: revision)
    File.write(File.join(source, "untracked"), "changed")
    watcher.tick(0)
    expect(watcher.status).to include("status" => "deferred")
    expect(watcher.status.fetch("reason")).to include("clean, fixed revision")
    expect(watcher).not_to have_received(:launch)
  end

  it "does not rewrite an unchanged disabled observation" do
    watcher.tick(0)
    before = File.binread(status_path)
    watcher.tick(5)
    expect(File.binread(status_path)).to eq(before)
  end

  it "defers incomplete GoodJob adoption to recovery before checking new inputs" do
    watcher.configure(true)
    write_metadata(journal_path, phase: "active", target: "a" * 40, good_job_adoption: { status: "pending" })
    watcher.tick(0)
    expect(watcher).to have_received(:launch).with("--recover")
    expect(watcher).not_to have_received(:signature)
  end

  it "refuses symlinked or public observations and preserves the original bytes" do
    watcher.configure(true)
    write_metadata(status_path, status: "waiting")
    File.chmod(0o644, status_path)
    expect(described_class.new(root).status).to include("status" => "deferred")
    File.unlink(status_path)
    File.symlink(journal_path, status_path)
    expect(described_class.new(root).status).to include("status" => "deferred")
  end
end
