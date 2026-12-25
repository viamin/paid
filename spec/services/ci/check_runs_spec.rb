# frozen_string_literal: true

require "spec_helper"
require_relative "../../../app/services/ci/check_runs"

RSpec.describe Ci::CheckRuns do
  let(:old) { { id: 1, app_slug: "github-actions", head_sha: "head", workflow_run_id: 11, conclusion: "cancelled" } }
  let(:current) { old.merge(id: 2, workflow_run_id: 22, conclusion: "success") }
  let(:workflow) { { id: 22, workflow_id: 7, head_sha: "head", superseded_run_ids: [ 11 ] } }

  def current_checks(checks, runs)
    described_class.current(checks: checks, workflow_runs: runs, head_sha: "head")
  end

  # @spec STAGED-CI-010
  it "removes only native checks proven replaced at the same head" do
    expect(current_checks([ old, current ], [ workflow ])).to eq([ current ])
    expect(old.fetch(:conclusion)).to eq("cancelled")
  end

  # @spec STAGED-CI-010
  it "retains third-party checks, other heads and unknown run identities" do
    checks = [ old.merge(app_slug: "third-party"), old.merge(head_sha: "other"), old.merge(workflow_run_id: nil), current ]
    expect(current_checks(checks, [ workflow ])).to eq(checks)
  end

  # @spec STAGED-CI-010
  it "retains failures when supersession provenance is incomplete or invalid" do
    [ [], [ workflow.merge(head_sha: "other") ], [ workflow.merge(workflow_id: nil) ],
      [ workflow.merge(superseded_run_ids: [ "11", 0, 22, 33 ]) ],
      [ workflow, { name: "truncated_results_sentinel" } ] ].each do |runs|
      expect(current_checks([ old, current ], runs)).to eq([ old, current ])
    end
  end

  # @spec STAGED-CI-010
  it "does not hide a failure or cancellation in the current run" do
    %w[failure cancelled].each do |conclusion|
      check = current.merge(conclusion: conclusion)
      expect(current_checks([ old, check ], [ workflow ])).to eq([ check ])
    end
  end
end
