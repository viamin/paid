# frozen_string_literal: true

require "spec_helper"
require_relative "../../scripts/lib/rspec_impact/results"

RSpec.describe Paid::RspecImpact, :no_db do
  let(:context) { { "candidate_sha" => "a" * 40, "run_id" => "51", "attempt" => "1" } }
  let(:plan) { { "execution_scope" => "selected", "spec_files" => %w[a b], "scope" => %w[a b c d e], "context" => context } }
  let(:jobs) { [ job("test-shard (0)", 0, 40), job("test-shard (1)", 5, 65) ] }

  def job(name, start, finish)
    origin = Time.utc(2026, 12, 10)
    { "name" => name, "status" => "completed", "conclusion" => "success", "run_id" => 51, "run_attempt" => 1, "head_sha" => "a" * 40,
      "started_at" => (origin + start).iso8601, "completed_at" => (origin + finish).iso8601,
      "steps" => [ { "name" => "Run tests", "started_at" => (origin + start + 10).iso8601,
                     "completed_at" => (origin + finish - 5).iso8601 } ] }
  end

  # @spec TEST-SUITE-059
  it "distinguishes total runner time, shard wall time, setup and test steps" do
    result = described_class.shard_metrics(jobs:, count: 2, context:, plan:)

    expect(result).to include("status" => "observed", "runner_seconds" => 100.0, "shard_wall_seconds" => 65.0,
      "selected_spec_count" => 2, "total_spec_count" => 5, "shard_count" => 2, "context" => context)
    expect(result.fetch("jobs").first).to include("setup_seconds" => 10.0, "test_step_seconds" => 25.0)
  end

  # @spec TEST-SUITE-059
  it "retains failed outcomes and recovery costs without claiming causal savings" do
    jobs.first["conclusion"] = "failure"
    jobs << job("Recover dropped test shards", 70, 100)
    result = described_class.shard_metrics(jobs:, count: 2, context:, plan:)

    expect(result.fetch("runner_seconds")).to eq(130.0)
    expect(result.fetch("jobs").map { |row| row.fetch("conclusion") }).to include("failure")
    expect(result).not_to have_key("savings")
  end

  # @spec TEST-SUITE-059
  it "rejects missing, duplicate or incomplete job evidence instead of recording zero cost" do
    [ [], jobs + [ jobs.first ], [ jobs.first.merge("completed_at" => nil), jobs.last ] ].each do |values|
      expect { described_class.shard_metrics(jobs: values, count: 2, context:, plan:) }
        .to raise_error(described_class::Unavailable)
    end
  end

  # @spec TEST-SUITE-059
  it "rejects a foreign run attempt and unknown selection size" do
    jobs.first["run_attempt"] = 2
    expect { described_class.shard_metrics(jobs:, count: 2, context:, plan:) }.to raise_error(described_class::Unavailable)
    expect { described_class.shard_metrics(jobs:, count: 2, context:, plan: {}) }.to raise_error(described_class::Unavailable)
  end

  # @spec TEST-SUITE-059
  it "retains observed recovery cost when a normal matrix job was never created" do
    values = [ jobs.first, job("Recover dropped test shards", 70, 100) ]
    result = described_class.shard_metrics(jobs: values, count: 2, context:, plan:)

    expect(result).to include("runner_seconds" => 70.0, "missing_normal_jobs" => [ "test-shard (1)" ])
  end
end
