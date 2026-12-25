# frozen_string_literal: true

require "spec_helper"
require_relative "../../scripts/lib/rspec_impact/execution"

RSpec.describe Paid::RspecImpact, :no_db do
  let(:revision) { "a" * 40 }
  let(:env) { { "GITHUB_EVENT_NAME" => "push", "GITHUB_REF" => "refs/heads/main", "GITHUB_SHA" => revision } }

  # @spec TEST-SUITE-042 TEST-SUITE-049
  it "leaves automatic main collection disabled by default" do
    expect(described_class.collection_enabled?(env)).to be(false)
  end

  # @spec TEST-SUITE-049
  it "collects a full main push explicitly named by the bootstrap SHA" do
    expect(described_class.collection_enabled?(env.merge("PAID_TIA_BOOTSTRAP_SHA" => revision))).to be(true)
  end

  # @spec TEST-SUITE-042 TEST-SUITE-049
  it "retains explicitly enabled automatic shadow collection" do
    expect(described_class.collection_enabled?(env.merge("PAID_TIA_SHADOW_ENABLED" => "true"))).to be(true)
  end

  # @spec TEST-SUITE-049
  it "does not bootstrap another revision or accept a malformed SHA" do
    [ "b" * 40, "main", "", nil ].each do |sha|
      expect(described_class.collection_enabled?(env.merge("PAID_TIA_BOOTSTRAP_SHA" => sha))).to be(false)
    end
  end

  # @spec TEST-SUITE-049
  it "rejects matching malformed candidate and bootstrap values" do
    expect(described_class.collection_enabled?(env.merge("GITHUB_SHA" => "main", "PAID_TIA_BOOTSTRAP_SHA" => "main"))).to be(false)
  end

  # @spec TEST-SUITE-049
  it "does not bootstrap PRs, manual rehearsals or workflow-run callbacks" do
    %w[pull_request workflow_dispatch workflow_run].each do |event|
      expect(described_class.collection_enabled?(env.merge("GITHUB_EVENT_NAME" => event, "PAID_TIA_BOOTSTRAP_SHA" => revision))).to be(false)
    end
  end

  # @spec TEST-SUITE-049
  it "does not collect from another branch even with either opt-in" do
    expect(described_class.collection_enabled?(env.merge("GITHUB_REF" => "refs/heads/topic",
      "PAID_TIA_BOOTSTRAP_SHA" => revision, "PAID_TIA_SHADOW_ENABLED" => "true"))).to be(false)
  end

  # @spec TEST-SUITE-049
  it "retains both kill switches over either opt-in" do
    enabled = env.merge("PAID_TIA_BOOTSTRAP_SHA" => revision, "PAID_TIA_SHADOW_ENABLED" => "true")
    [ { "PAID_TIA_DISABLED" => "true" }, { "RSPEC_IMPACT_DISABLED" => "1" } ].each do |kill|
      expect(described_class.collection_enabled?(enabled.merge(kill))).to be(false)
    end
  end
end
