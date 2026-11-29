# frozen_string_literal: true

require "spec_helper"
require "ostruct"
require_relative "../../../app/services/ci/stage_policy"

RSpec.describe Ci::StagePolicy, :no_db do
  let(:project) { Struct.new(:review_settings).new({ "ci_stages" => { "ready_checks" => [ "Ready CI" ], "deferred_checks" => [ "fuzz" ] } }) }
  let(:policy) { described_class.new(project.review_settings) }
  let(:check) { { id: 10, name: "Ready CI", status: "completed", conclusion: "success", head_sha: "head", app_slug: "github-actions" } }

  # @spec STAGED-CI-001
  it "requires successful current-head GitHub Actions evidence" do
    expect(policy.ready?(checks: [ check ], head_sha: "head")).to be(true)
    expect(policy.ready?(checks: [], head_sha: "head")).to be(false)
    %w[skipped neutral failure cancelled].each do |conclusion|
      expect(policy.ready?(checks: [ check.merge(conclusion: conclusion) ], head_sha: "head")).to be(false)
    end
  end

  # @spec STAGED-CI-001
  it "rejects pending, stale-head and other-app evidence" do
    [ { status: "in_progress" }, { head_sha: "old" }, { app_slug: "other" } ].each do |change|
      expect(policy.ready?(checks: [ check.merge(change) ], head_sha: "head")).to be(false)
    end
  end

  # @spec STAGED-CI-001
  it "does not reuse a superseded success" do
    expect(policy.ready?(checks: [ check, check.merge(id: 11, conclusion: "skipped") ], head_sha: "head")).to be(false)
  end

  # @spec STAGED-CI-010
  it "requires the ready gate to belong to the current workflow when inventory is supplied" do
    runs = [ { id: 22 } ]
    expect(policy.ready?(checks: [ check.merge(workflow_run_id: 11) ], head_sha: "head", workflow_runs: runs)).to be(false)
    expect(policy.ready?(checks: [ check ], head_sha: "head", workflow_runs: runs)).to be(false)
    expect(policy.ready?(checks: [ check.merge(workflow_run_id: 22) ], head_sha: "head", workflow_runs: runs)).to be(true)
  end

  # @spec STAGED-CI-002
  it "defers only explicitly configured checks and ready gates during draft" do
    expect(policy.deferred?("fuzz")).to be(true)
    expect(policy.deferred?("Ready CI")).to be(true)
    expect(policy.deferred?("test")).to be(false)
  end

  # @spec STAGED-CI-004
  it "preserves unconfigured projects" do
    project.review_settings = {}
    expect(policy.active?).to be(false)
    expect(policy.ready?(checks: [], head_sha: "head")).to be(true)
  end

  # @spec STAGED-CI-004
  it "fails closed for malformed policy" do
    project.review_settings["ci_stages"] = { "ready_checks" => "Ready CI" }
    expect(policy.valid?).to be(false)
    expect(policy.ready?(checks: [ check ], head_sha: "head")).to be(false)
  end
end
