# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../lib/paid/worker_admission"
require_relative "../../../lib/paid/worker_admission/slot_pool"

RSpec.describe Paid::WorkerAdmission do
  describe ".process_start_ticks" do
    it "rejects malformed process metadata with a clear identity error" do
      allow(File).to receive(:read).with("/proc/self/stat").and_return("unknown")

      expect { described_class.process_start_ticks }
        .to raise_error(ArgumentError, /process start identity/)
    end
  end

  # @spec TEMPORAL-ORCHESTRATION-029
  describe ".slot_pool_directory" do
    let(:boot_id) { "9b330e3e-a816-41a3-bbbb-a7c34a3ae578" }
    let(:init_start) { "1234" }

    before do
      allow(File).to receive(:read).and_call_original
      allow(File).to receive(:read).with("/proc/sys/kernel/random/boot_id").and_return("#{boot_id}\n")
      allow(File).to receive(:read).with("/proc/1/stat").and_return("1 (container init) #{[ 'S', *Array.new(18, '0'), init_start ].join(' ')}")
    end

    it "shares a workspace budget across worker process generations in one boot" do
      allow(Process).to receive(:pid).and_return(100, 200)
      first = described_class.slot_pool_directory(workspace: "/paid", environment: {})
      second = described_class.slot_pool_directory(workspace: "/paid", environment: {})

      expect(first).to eq(second)
      expect(first).to eq("/paid/tmp/worker-slot-pools/#{boot_id}-#{init_start}")
      expect(Process).not_to have_received(:pid)
    end

    it "avoids prior inode metadata after a container restart in the same kernel" do
      first = described_class.slot_pool_directory(workspace: "/paid", environment: {})
      allow(File).to receive(:read).with("/proc/1/stat").and_return("1 (new init) #{[ 'S', *Array.new(18, '0'), '5678' ].join(' ')}")

      expect(described_class.slot_pool_directory(workspace: "/paid", environment: {})).not_to eq(first)
    end

    it "avoids prior inode metadata when init ticks repeat after a kernel reboot" do
      first = described_class.slot_pool_directory(workspace: "/paid", environment: {})
      allow(File).to receive(:read).with("/proc/sys/kernel/random/boot_id").and_return("4739ecdf-354b-4786-92c6-5da2cc34e7bc\n")

      expect(described_class.slot_pool_directory(workspace: "/paid", environment: {})).not_to eq(first)
    end

    it "starts a fresh pool after restart without modifying rejected prior metadata" do
      Dir.mktmpdir("worker-pool-restart") do |workspace|
        previous = described_class.slot_pool_directory(workspace:, environment: {})
        described_class::SlotPool.new(directory: previous, name: "agent-activity", capacity: 1)
        path = File.join(previous, "agent-activity.capacity")
        metadata = JSON.parse(File.read(path))
        metadata.fetch("leases").first[0] += 1
        rejected = JSON.generate(metadata)
        File.write(path, rejected)
        expect { described_class::SlotPool.new(directory: previous, name: "agent-activity", capacity: 1) }
          .to raise_error(described_class::SlotPool::IdentityError)
        allow(File).to receive(:read).with("/proc/1/stat").and_return("1 (new init) #{[ 'S', *Array.new(18, '0'), '5678' ].join(' ')}")

        current = described_class.slot_pool_directory(workspace:, environment: {})
        pool = described_class::SlotPool.new(directory: current, name: "agent-activity", capacity: 1)
        permit = pool.acquire
        expect(permit).not_to be_nil
        expect(pool.acquire).to be_nil
        expect(File.read(path)).to eq(rejected)
      ensure
        permit&.close
      end
    end

    it "preserves the explicit directory without requiring boot metadata" do
      allow(File).to receive(:read).and_raise(Errno::ENOENT)

      expect(described_class.slot_pool_directory(workspace: "/paid",
        environment: { "PAID_WORKER_SLOT_POOL_DIRECTORY" => "/shared/pool" })).to eq("/shared/pool")
      expect(File).not_to have_received(:read)
    end

    it "refuses malformed kernel boot identity" do
      allow(File).to receive(:read).with("/proc/sys/kernel/random/boot_id").and_return("unknown")

      expect { described_class.slot_pool_directory(workspace: "/paid", environment: {}) }
        .to raise_error(ArgumentError, /boot identity/)
    end

    it "refuses malformed namespace-init identity" do
      allow(File).to receive(:read).with("/proc/1/stat").and_return("unknown")

      expect { described_class.slot_pool_directory(workspace: "/paid", environment: {}) }
        .to raise_error(ArgumentError, /init identity/)
    end

    it "refuses missing boot metadata instead of falling back to a stale directory" do
      allow(File).to receive(:read).with("/proc/sys/kernel/random/boot_id").and_raise(Errno::ENOENT)

      expect { described_class.slot_pool_directory(workspace: "/paid", environment: {}) }
        .to raise_error(Errno::ENOENT)
    end
  end
end
