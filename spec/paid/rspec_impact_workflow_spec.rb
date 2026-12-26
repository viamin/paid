# frozen_string_literal: true

require "spec_helper"
require "psych"
require_relative "../../scripts/lib/rspec_impact"

RSpec.describe Paid::RspecImpact, :no_db do
  let(:jobs) { Psych.safe_load_file(File.expand_path("../../.github/workflows/ci.yml", __dir__), aliases: true).fetch("jobs") }

  def duplicate_mapping_keys(node)
    own = if node.is_a?(Psych::Nodes::Mapping)
      node.children.each_slice(2).map { |key, _value| key.value }.tally.filter_map { |key, count| key if count > 1 }
    else
      []
    end
    own + Array(node.children).flat_map { |child| duplicate_mapping_keys(child) }
  end

  # @spec TEST-SUITE-048
  it "has no duplicate CI mapping keys" do
    tree = Psych.parse_file(File.expand_path("../../.github/workflows/ci.yml", __dir__))
    expect(duplicate_mapping_keys(tree)).to be_empty
  end

  # @spec TEST-SUITE-058
  it "uses the preflight count for the matrix, recovery, verification and coverage" do
    count = "${{ needs.mcp-write-tool-inventory.outputs.shard_count }}"
    expect(jobs.fetch("test-shards").dig("strategy", "matrix", "shard"))
      .to eq("${{ fromJSON(needs.mcp-write-tool-inventory.outputs.shards) }}")
    %w[test-shards shard-recovery test].each do |name|
      expect(jobs.fetch(name).dig("env", "RSPEC_SHARD_COUNT")).to eq(count)
    end
    expect(jobs.fetch("shard-status").fetch("steps").first.dig("env", "SHARD_COUNT")).to eq(count)
  end

  # @spec TEST-SUITE-058
  it "passes the trusted shard index through the environment instead of expanding it in shell commands" do
    shard_job = jobs.fetch("test-shards")
    runs = shard_job.fetch("steps").filter_map { |step| step["run"] }

    expect(shard_job.fetch("env").fetch("RSPEC_SHARD_INDEX")).to eq("${{ matrix.shard }}")
    expect(runs).not_to include(a_string_including("${{ matrix.shard }}"))
    expect(runs).to include(a_string_including("${RSPEC_SHARD_INDEX}"))
  end

  # @spec TEST-SUITE-058 TEST-SUITE-059
  it "exposes the tuning variable and retains timing artifacts without making telemetry a test gate" do
    preflight = jobs.fetch("mcp-write-tool-inventory")
    plan = preflight.fetch("steps").find { |step| step["id"] == "impact_plan" }
    expect(plan.dig("env", "PAID_TIA_PR_SHARDS")).to eq("${{ vars.PAID_TIA_PR_SHARDS }}")
    expect(preflight.fetch("outputs").keys).to include("shard_count", "shards")
    metrics = jobs.fetch("test").fetch("steps").find { |step| step["name"] == "Record shard rollout timings" }
    expect(metrics).to include("continue-on-error" => true)
    expect(metrics.fetch("run")).to include("bin/rspec-impact metrics")
  end

  # @spec TEST-SUITE-047 TEST-SUITE-048
  it "computes one preflight plan for normal and recovered shards" do
    preflight = jobs.fetch("mcp-write-tool-inventory")
    plans = jobs.values.flat_map { |job| job.fetch("steps", []) }
      .select { |step| step.fetch("run", "").include?("bin/rspec-impact plan ") }
    expect(plans.size).to eq(1)
    expect(preflight.fetch("steps")).to include(plans.first)
    expect(preflight.fetch("outputs").keys).to include("impact_scope", "plan_sha256")
    %w[test-shards shard-recovery].each do |name|
      job = jobs.fetch(name)
      expect(Array(job.fetch("needs"))).to include("mcp-write-tool-inventory")
      expect(job.fetch("env")).to include("RSPEC_IMPACT_RECORD_EXECUTION" => "true",
        "RSPEC_IMPACT_PLAN_SHA256" => "${{ needs.mcp-write-tool-inventory.outputs.plan_sha256 }}")
      expect(job.fetch("steps").any? { |step| step.dig("with", "name") == "rspec-impact-plan" }).to be(true)
      checkout = job.fetch("steps").find { |step| step.fetch("uses", "").start_with?("actions/checkout@") }
      expect(checkout.dig("with", "fetch-depth")).to eq(0)
    end
  end

  # @spec MAIN-CI-009 TEST-SUITE-048
  it "forces recovery branch PRs through full verification" do
    plan = jobs.fetch("mcp-write-tool-inventory").fetch("steps").find { |step| step["id"] == "impact_plan" }
    expect(plan.fetch("env").fetch("RSPEC_IMPACT_FORCE_FULL")).to include("startsWith(github.event.pull_request.head.ref, 'paid/main-ci-recovery-')")
  end

  # @spec TEST-SUITE-049
  it "shares one preflight collection decision across normal and recovered shards" do
    outputs = jobs.fetch("mcp-write-tool-inventory").fetch("outputs")
    expect(outputs).to include("collection_enabled" => "${{ steps.impact_plan.outputs.collection_enabled }}",
      "impact_disabled" => "${{ steps.impact_plan.outputs.impact_disabled }}")
    %w[test-shards shard-recovery].each do |name|
      expect(jobs.fetch(name).fetch("env")).to include(
        "RSPEC_IMPACT_COLLECT" => "${{ needs.mcp-write-tool-inventory.outputs.collection_enabled }}",
        "RSPEC_IMPACT_DISABLED" => "${{ needs.mcp-write-tool-inventory.outputs.impact_disabled }}")
    end
  end

  # @spec TEST-SUITE-049
  it "keeps bootstrap publication restricted to the matching trusted main-push producer" do
    publisher = Psych.safe_load_file(File.expand_path("../../.github/workflows/test-impact-baseline.yml", __dir__), aliases: true)
    condition = publisher.fetch("jobs").fetch("publish").fetch("if")
    expect(condition).to include("github.event_name == 'workflow_dispatch' && vars.PAID_TIA_SHADOW_ENABLED == 'true'",
      "github.event_name == 'workflow_run'", "github.event.workflow_run.event == 'push'",
      "github.event.workflow_run.head_repository.full_name == github.repository", "vars.PAID_TIA_DISABLED != 'true'",
      "vars.PAID_TIA_BOOTSTRAP_SHA == github.event.workflow_run.head_sha")
    expect(publisher.fetch("on", publisher[true]).fetch("workflow_run").fetch("branches")).to eq([ "main" ])
  end

  # @spec TEST-SUITE-048
  it "requires finalized execution evidence before the stable check can report its scope" do
    job = jobs.fetch("test")
    gate = job.fetch("steps").find { |step| step["id"] == "shard_success" }
    verifier = job.fetch("steps").find { |step| step["id"] == "execution" }
    checkout = job.fetch("steps").find { |step| step.fetch("uses", "").start_with?("actions/checkout@") }
    expect(gate).not_to be_nil
    expect(verifier).not_to be_nil
    expect(checkout.dig("with", "ref")).to eq("${{ github.sha }}")
    expect(verifier.fetch("run")).to include("bin/rspec-impact verify-execution")
    expect(verifier.fetch("env")).to include("RSPEC_IMPACT_PROCESS_SUCCESS" => "${{ steps.shard_success.outcome == 'success' && 'true' || 'false' }}")
    expect(job.fetch("steps").index(verifier)).to be > job.fetch("steps").index(gate)
    marker = job.fetch("steps").find { |step| step.fetch("name", "").start_with?("Verified test scope ") }
    expect(marker.fetch("name")).to include("${{ steps.execution.outputs.base_sha }}", "${{ steps.execution.outputs.integration_sha }}")
  end
end
