# frozen_string_literal: true

require "rspec"
require "tmpdir"
require "fileutils"
require_relative "../../../../lib/paid/worker_admission/slot_pool"

RSpec.describe Paid::WorkerAdmission::SlotPool do # @spec TEMPORAL-ORCHESTRATION-027
  let(:directory) { Dir.mktmpdir("slot-pool") }

  after { FileUtils.remove_entry(directory) }

  def pool(capacity = 1)
    described_class.new(directory: directory, name: "agent-activity", capacity:)
  end

  it "shares a fixed budget across generations and returns it on release" do
    first = pool
    replacement = pool
    lease = first.acquire
    expect(lease).not_to be_nil
    expect(replacement.acquire).to be_nil
    lease.close
    replacement.acquire.close
  end

  it "rejects a different configured capacity" do
    pool(1)
    expect { pool(2) }.to raise_error(ArgumentError, /capacity/)
  end

  it "releases capacity when a process exits" do
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      lease = pool.acquire
      writer.write(lease ? "owned" : "missing")
      writer.close
      exit! 0
    end
    writer.close
    expect(reader.read).to eq("owned")
    Process.wait(pid)
    pool.acquire.close
  ensure
    reader&.close
  end

  it "rejects unsafe pool names and symlinked lease files" do
    expect { described_class.new(directory: directory, name: "../escape", capacity: 1) }.to raise_error(ArgumentError)
    File.write(File.join(directory, "other"), "")
    File.symlink(File.join(directory, "other"), File.join(directory, "agent-activity-0.lock"))
    expect { pool.acquire }.to raise_error(SystemCallError)
  end

  it "refuses a replaced lease while an earlier generation still owns it" do
    first = pool
    lease = first.acquire
    path = File.join(directory, "agent-activity-0.lock")
    File.rename(path, "#{path}.held")
    File.write(path, "", perm: 0o600)
    expect { first.acquire }.to raise_error(ArgumentError, /identity/)
    expect { pool }.to raise_error(ArgumentError, /identity/)
  ensure
    lease&.close
  end

  it "does not recreate a missing lease behind a live generation" do
    first = pool
    lease = first.acquire
    File.unlink(File.join(directory, "agent-activity-0.lock"))
    expect { pool }.to raise_error(SystemCallError)
  ensure
    lease&.close
  end
end
