# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require_relative "../../scripts/lib/rspec_impact/execution"

RSpec.describe Paid::RspecImpact, :no_db do
  let(:root) { Dir.mktmpdir("impact-execution") }
  let(:scope) { %w[spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb] }
  let(:context) do
    { "event_name" => "pull_request", "candidate_sha" => "a" * 40, "pr_head_sha" => "b" * 40, "base_sha" => "c" * 40,
      "policy_sha" => "c" * 40, "base_ref" => "main", "run_id" => "51", "attempt" => "1", "pr_number" => "2" }
  end
  let(:plan) do
    { "status" => "selected", "execution_scope" => "selected", "full_verification_required" => false,
      "rollout_blockers" => [], "context" => context, "scope" => scope, "spec_files" => [ scope.first ] }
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

  def execution(value = plan, index: 0)
    described_class.execution(root:, count: 2, index:, plan: value, context:)
  end

  # @spec TEST-SUITE-047
  it "executes every selected file only in its normal partition" do
    selected = (0...2).map { |index| execution(index:) }

    expect(selected.map { |result| result.fetch("scope") }).to eq(%w[selected selected])
    expect(selected.flat_map { |result| result.fetch("spec_files") }).to eq([ scope.first ])
  end

  # @spec TEST-SUITE-047
  it "represents a valid empty selection without replacing it with the full suite" do
    expect(execution(plan.merge("spec_files" => []))).to include("scope" => "selected", "spec_files" => [])
  end

  # @spec TEST-SUITE-047
  it "retains full scope for stale, incompatible or malformed plans" do
    values = [ nil, {}, plan.merge("context" => context.merge("attempt" => "2")),
      plan.merge("spec_files" => [ "../other_spec.rb" ]), plan.merge("scope" => scope.drop(1)),
      plan.merge("rollout_blockers" => [ "source_inspection_audit_incomplete" ]) ]

    values.each do |value|
      expect(execution(value)).to include("scope" => "full", "spec_files" => Paid::RspecShards.select(root:, count: 2, index: 0))
    end
  end

  # @spec TEST-SUITE-048
  it "restores full execution when the kill switch is active" do
    allow(ENV).to receive(:[]).with("PAID_TIA_DISABLED").and_return("true")

    expect(execution).to include("scope" => "full", "spec_files" => Paid::RspecShards.select(root:, count: 2, index: 0))
  end
end
