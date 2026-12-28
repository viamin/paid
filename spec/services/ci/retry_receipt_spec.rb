# frozen_string_literal: true

require "rails_helper"

RSpec.describe Ci::RetryReceipt do
  let(:receipt) { { "head_sha" => "head", "runs" => { "10" => 2 } } }
  let(:old_red) { { name: "CI", conclusion: "failure", head_sha: "head", app_slug: "github-actions", workflow_run_id: 10 } }

  # @spec AUTO-MERGE-020
  it "suppresses stale red for a pending attempt while retaining unrelated failures" do
    pending = { workflow_run: true, head_sha: "head", app_slug: "github-actions", workflow_run_id: 10, run_attempt: 2, status: "in_progress" }
    unrelated = { name: "Other" }

    retry_receipt = described_class.new(receipt:, head_sha: "head", observing: false, checks: [ pending ])
    expect(retry_receipt.actionable([ old_red, unrelated ])).to eq([ unrelated ])
  end

  it "waits for an in-flight provider attempt even if the local receipt was lost" do
    pending = { workflow_run: true, workflow_run_id: 10, head_sha: "head", run_attempt: 2, status: "in_progress" }
    retry_receipt = described_class.new(receipt: nil, head_sha: "head", observing: false, checks: [ pending ])

    expect(retry_receipt.actionable([ old_red ])).to be_empty
  end

  it "allows a terminal red attempt to trigger repair immediately" do
    red = old_red.merge(workflow_run: true, run_attempt: 2, status: "completed")

    retry_receipt = described_class.new(receipt:, head_sha: "head", observing: true, checks: [ red ])
    expect(retry_receipt.actionable([ old_red, red ])).to eq([ red ])
  end

  it "keeps a new red job actionable after the workflow finishes successfully" do
    old = old_red.merge(id: 1)
    current = old_red.merge(id: 2)
    success = { workflow_run: true, head_sha: "head", app_slug: "github-actions", workflow_run_id: 10, run_attempt: 2, status: "completed", conclusion: "success" }
    receipt_with_checks = receipt.merge("prior_checks" => { "10" => [ "1" ] })

    retry_receipt = described_class.new(receipt: receipt_with_checks, head_sha: "head", observing: true, checks: [ success ])
    expect(retry_receipt.actionable([ old, current ])).to eq([ current ])
  end

  it "requires provider-owned failure evidence on the current head before requesting a rerun" do
    workflow = { workflow_run: true, workflow_run_id: 10, head_sha: "head", run_attempt: 1,
                 status: "completed", conclusion: "failure" }
    retry_receipt = described_class.new(receipt: nil, head_sha: "head", observing: false, checks: [ workflow ])

    expect(retry_receipt.rerunnable?(old_red)).to be true
    expect(retry_receipt.rerunnable?(old_red.merge(app_slug: "third-party"))).to be false
    expect(retry_receipt.rerunnable?(old_red.merge(head_sha: "elsewhere"))).to be false
    expect(retry_receipt).not_to be_rerunnable(old_red.merge(workflow_run_id: 99))
  end

  it "defers rerunning an observed failure when the workflow inventory is incomplete" do
    failed = { workflow_run: true, workflow_run_id: 10, head_sha: "head", run_attempt: 1,
               status: "completed", conclusion: "failure" }
    sentinel = { workflow_run: true, workflow_run_id: 0 }

    retry_receipt = described_class.new(receipt: nil, head_sha: "head", observing: false, checks: [ failed, sentinel ])
    expect(retry_receipt.rerunnable?(old_red)).to be false
  end

  it "bounds the wait for an unobserved attempt and scopes it to the exact head" do
    expect(described_class.new(receipt:, head_sha: "head", observing: true, checks: []).actionable([ old_red ])).to be_empty
    expect(described_class.new(receipt:, head_sha: "head", observing: false, checks: []).actionable([ old_red ])).to eq([ old_red ])
    expect(described_class.new(receipt:, head_sha: "new", observing: true, checks: []).actionable([ old_red ])).to eq([ old_red ])
  end
end
