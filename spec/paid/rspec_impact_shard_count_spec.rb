# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require_relative "../../scripts/lib/rspec_impact/execution"

RSpec.describe Paid::RspecImpact, :no_db do
  let(:root) { Dir.mktmpdir("pr-shard-count") }
  let(:scope) { (1..5).map { |index| "spec/file_#{index}_spec.rb" } }
  let(:context) do
    { "event_name" => "pull_request", "candidate_sha" => "a" * 40, "pr_head_sha" => "b" * 40,
      "base_sha" => "c" * 40, "policy_sha" => "c" * 40, "base_ref" => "main", "run_id" => "51", "attempt" => "1", "pr_number" => "2" }
  end
  let(:plan) do
    { "status" => "selected", "execution_scope" => "selected", "full_verification_required" => false,
      "rollout_blockers" => [], "context" => context, "scope" => scope, "spec_files" => scope.first(2) }
  end

  around do |example|
    FileUtils.mkdir_p(File.join(root, "spec"))
    scope.each { |path| File.write(File.join(root, path), "# example\n") }
    example.run
  ensure
    FileUtils.remove_entry(root)
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("PAID_TIA_DISABLED").and_return(nil)
    allow(ENV).to receive(:[]).with("RSPEC_IMPACT_DISABLED").and_return(nil)
    allow(ENV).to receive(:[]).with("PAID_TIA_SELECTIVE_ENABLED").and_return("true")
  end

  # @spec TEST-SUITE-058
  it "defaults an authorized selected PR to one shard" do
    expect(described_class.execution_shard_count(root:, plan:, context:, requested: nil)).to eq(1)
    expect(described_class.execution_shard_count(root:, plan:, context:, requested: "")).to eq(1)
  end

  # @spec TEST-SUITE-058
  it "accepts each supported count including the five-shard rollback" do
    (1..5).each do |count|
      expect(described_class.execution_shard_count(root:, plan:, context:, requested: count.to_s)).to eq(count)
    end
  end

  # @spec TEST-SUITE-058
  it "uses five when configuration is malformed or outside the supported range" do
    %w[0 6 -1 1.5 01 invalid].each do |requested|
      expect(described_class.execution_shard_count(root:, plan:, context:, requested:)).to eq(5)
    end
  end

  # @spec TEST-SUITE-058
  it "retains five for full, shadow, stale and malformed selection plans" do
    [ nil, plan.merge("execution_scope" => "full"), plan.merge("status" => "fallback"),
      plan.merge("context" => context.merge("attempt" => "2")), plan.merge("spec_files" => [ "unknown" ]) ].each do |value|
      expect(described_class.execution_shard_count(root:, plan: value, context:, requested: "1")).to eq(5)
    end
  end

  # @spec TEST-SUITE-058
  it "retains five on main and when selection is disabled" do
    expect(described_class.execution_shard_count(root:, plan:, context: context.merge("event_name" => "push"), requested: "1")).to eq(5)
    allow(ENV).to receive(:[]).with("PAID_TIA_SELECTIVE_ENABLED").and_return("false")
    expect(described_class.execution_shard_count(root:, plan:, context:, requested: "1")).to eq(5)
  end
end
