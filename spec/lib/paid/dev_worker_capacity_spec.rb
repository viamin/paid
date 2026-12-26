# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../bin/lib/dev_worker_capacity"

RSpec.describe Paid::DevWorkerCapacity do
  let(:root) { Dir.mktmpdir("worker-capacity") }
  let(:error) { Paid::WorkerAdmission::AdmissionError }

  after { FileUtils.remove_entry(root) }

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "limits available memory by the cgroup and defers below two GiB" do
    File.write(File.join(root, "meminfo"), "MemAvailable: 4194304 kB\n")
    File.write(File.join(root, "memory.max"), "max")
    expect { described_class.check_memory(root, root) }.not_to raise_error
    File.write(File.join(root, "memory.max"), (3 * 1024**3).to_s)
    File.write(File.join(root, "memory.current"), (1024**3).to_s)
    expect { described_class.check_memory(root, root) }.not_to raise_error
    File.write(File.join(root, "memory.current"), (1024**3 + 1).to_s)
    expect { described_class.check_memory(root, root) }.to raise_error(error, /two GiB/)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  it "reserves both worker pools after accounting for active and reserved connections" do
    profiles = { "agent" => { "activity_slots" => 10, "local_activity_slots" => 2 },
                 "poll" => { "activity_slots" => 2, "local_activity_slots" => 1 } }
    connection = double
    allow(connection).to receive(:select_value).and_return(100, 5, 51)
    expect { described_class.check_database(connection, profiles, 20) }.not_to raise_error
    allow(connection).to receive(:select_value).and_return(100, 5, 52)
    expect { described_class.check_database(connection, profiles, 20) }.to raise_error(error, /headroom/)
  end
end
