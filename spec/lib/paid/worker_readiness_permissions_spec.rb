# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../lib/paid/worker_readiness"

RSpec.describe Paid::WorkerReadiness do # @spec TEMPORAL-ORCHESTRATION-028
  it "publishes private readiness files for process-bound handoff" do
    Dir.mktmpdir("worker-ready") do |directory|
      path = File.join(directory, "ready")
      described_class.write_payload(path, '{"pid":123}')
      expect(File.stat(path).mode & 0o777).to eq(0o600)
      expect(File.read(path)).to eq('{"pid":123}')
    end
  end
end
