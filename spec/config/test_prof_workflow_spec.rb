# frozen_string_literal: true

require "spec_helper"
require "yaml"

# Configuration files have no Ruby class.
# rubocop:disable RSpec/DescribeClass
RSpec.describe "Manual test profiling workflow", :no_db do
  let(:workflow) { YAML.safe_load_file(File.expand_path("../../.github/workflows/test_prof.yml", __dir__)) }
  let(:trigger) { workflow.fetch("on", workflow[true]) }

  # @spec TEST-SUITE-009
  it "allows the known serial suite to finish within a bounded job" do
    expect(workflow.fetch("jobs").fetch("profile").fetch("timeout-minutes")).to be >= 360
  end

  # @spec TEST-SUITE-043
  it "offers paired measurement without removing either factory profiler" do
    options = trigger.fetch("workflow_dispatch").fetch("inputs").fetch("profiler").fetch("options")
    expect(options).to include("factory_prof", "factory_doctor", "impact_pair")
  end

  # @spec TEST-SUITE-043
  it "queues manual profiling without cancelling an existing run" do
    expect(workflow.fetch("concurrency").fetch("cancel-in-progress")).to be(false)
    expect(workflow.fetch("concurrency").fetch("group")).to include("${{ github.run_id }}")
  end

  # @spec TEST-SUITE-043
  it "runs tests with the restricted database role" do
    expect(workflow.fetch("jobs").fetch("profile").fetch("env").fetch("DB_USERNAME")).to eq("paid_runtime")
  end

  # @spec TEST-SUITE-045
  it "keeps build scratch outside the collected checkout" do
    expect(workflow.fetch("jobs").fetch("profile").fetch("env").fetch("TMPDIR")).to include("${{ runner.temp }}")
  end
end

# rubocop:enable RSpec/DescribeClass
