# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe DesignDeliveries::FollowThrough do
  include_context "with design delivery"

  # @spec AUTO-MERGE-024 AUTO-MERGE-023 PARTIAL-CLOSEOUT-077
  it "merges the exact authorized head with auto-merge off and records explicit delivery without closing prematurely" do
    expect(execute).to eq(:audit_pending)
    expect(client).to have_received(:merge_pull_request).with(project.full_name, pull_request.github_number,
      merge_method: Automation::Configuration::AutoMerge.from_project(project).merge_method, expected_head_sha: head).once
    expect(authorization.reload.merged_sha).to eq(merged_sha)
    expect(issue.reload.github_state).to eq("open")
    expect(client).not_to have_received(:update_issue)
    expect(issue.agent_runs.where(goal: "analyze_issue").count).to eq(1)
    expect(issue.shared_delivery_evidence_associations.sole).to have_attributes(revision: merged_sha, pull_request_id: pull_request.id)
  end

  # @spec AUTO-MERGE-024
  it "does nothing after revocation" do
    authorization.update!(revoked_at: Time.current)
    expect(execute).to eq(:authority_changed)
    expect(client).not_to have_received(:merge_pull_request)
  end

  # @spec AUTO-MERGE-024
  it "refuses remote intent changes before local sync" do
    authorization
    allow(client).to receive(:issue).and_return(OpenStruct.new(title: issue.title, body: "Implement it", state: "open"))
    expect(execute).to eq(:authority_changed)
    expect(client).not_to have_received(:merge_pull_request)
  end

  # @spec AUTO-MERGE-024
  it "refuses changed heads and failed checks" do
    authorization
    pr.head.sha = "b" * 40
    expect(execute).to eq(:head_changed)
    pr.head.sha = head
    allow(client).to receive(:check_runs_for_ref).and_return([ { name: "ci", conclusion: "failure" } ])
    expect(execute).to eq(:merge_blocked)
    expect(client).not_to have_received(:merge_pull_request)
  end

  # @spec AUTO-MERGE-023 PARTIAL-CLOSEOUT-077
  it "recovers an already merged revision and does not associate unrelated linked work" do
    unrelated = create(:issue, project:)
    authorization
    pr.merged = true
    pr.state = "closed"
    2.times { expect(execute).to eq(:audit_pending) }
    expect(client).not_to have_received(:merge_pull_request)
    expect(issue.shared_delivery_evidence_associations.count).to eq(1)
    expect(unrelated.shared_delivery_evidence_associations).to be_empty
    expect(unrelated.reload.github_state).to eq("open")
  end

  # @spec PARTIAL-CLOSEOUT-077 AUTO-MERGE-023
  it "closes accepted design criteria through guarded closeout only once" do
    expect(execute).to eq(:audit_pending)
    complete_audit
    2.times { expect(execute).to eq(:completed) }
    expect(client).to have_received(:update_issue).once
    expect(issue.reload).to be_closeout_resolved
    expect(authorization.reload.completed_at).to be_present
  end

  # @spec PARTIAL-CLOSEOUT-077
  it "leaves partial criteria and implementation scope open" do
    execute
    complete_audit(unmet: DesignDeliveryAuthorization::DESIGN_SCOPE_CRITERION)
    expect(execute).to eq(:criteria_incomplete)
    expect(issue.reload.github_state).to eq("open")
    expect(client).not_to have_received(:update_issue)
    expect(PartialCloseouts::Assessment.call(issue).criteria).to include(
      include("criterion" => DesignDeliveryAuthorization::DESIGN_SCOPE_CRITERION, "state" => "unmet"))
  end

  # @spec PARTIAL-CLOSEOUT-077 AUTO-MERGE-023
  it "retries a failed close write without repeating the merge" do
    execute
    complete_audit
    allow(client).to receive(:update_issue).and_raise(GithubClient::Error, "unavailable")
    expect(execute).to eq(:github_failed)
    allow(client).to receive(:update_issue).and_return(OpenStruct.new(state: "closed"))
    expect(execute).to eq(:completed)
    expect(client).to have_received(:merge_pull_request).once
  end

  # @spec PARTIAL-CLOSEOUT-077 AUTO-MERGE-023
  it "reconciles provider closure after a lost response without a second close write" do
    execute
    complete_audit
    allow(client).to receive(:issue).and_return(OpenStruct.new(title: issue.title, body: issue.body, state: "closed"))
    expect(execute).to eq(:completed)
    expect(client).not_to have_received(:update_issue)
    expect(issue.reload.github_state).to eq("closed")
  end

  # @spec AUTO-MERGE-023
  it "recovers a merge whose successful response was lost" do
    allow(client).to receive(:merge_pull_request) do
      pr.merged = true
      pr.state = "closed"
      raise GithubClient::Error, "response lost"
    end
    expect { execute }.to raise_error(GithubClient::Error)
    expect(execute).to eq(:audit_pending)
    expect(client).to have_received(:merge_pull_request).once
  end

  # @spec PARTIAL-CLOSEOUT-077
  it "stops closure after post-merge revocation" do
    execute
    complete_audit
    authorization.update!(revoked_at: Time.current)
    expect(execute).to eq(:authority_changed)
    expect(client).not_to have_received(:update_issue)
  end

  # @spec PARTIAL-CLOSEOUT-077
  it "does not close from a changed delivered revision" do
    execute
    complete_audit
    pr.merge_commit_sha = "d" * 40
    expect(execute).to eq(:authority_changed)
    expect(client).not_to have_received(:update_issue)
  end

  # @spec PARTIAL-CLOSEOUT-077 AUTO-MERGE-023
  it "finishes verified closure when sync observed GitHub before the worker recovered" do
    execute
    complete_audit
    issue.update!(github_state: "closed", closed_at: Time.current)
    allow(client).to receive(:issue).and_return(OpenStruct.new(title: issue.title, body: issue.body, state: "closed"))
    expect(execute).to eq(:completed)
    expect(client).not_to have_received(:update_issue)
    expect(issue.reload).to be_closeout_resolved
  end

  # @spec AUTO-MERGE-023 PARTIAL-CLOSEOUT-077
  it "admits delivery evidence when sync closed the target before the first observation" do
    allow(client).to receive(:merge_pull_request) do
      pr.merged = true
      pr.state = "closed"
      issue.update!(github_state: "closed", closed_at: Time.current)
      raise GithubClient::Error, "response lost"
    end
    expect { execute }.to raise_error(GithubClient::Error)
    allow(client).to receive(:issue).and_return(OpenStruct.new(title: issue.title, body: issue.body, state: "closed"))

    2.times { expect(execute).to eq(:externally_closed) }
    expect(authorization.reload.merged_sha).to eq(merged_sha)
    expect(issue.shared_delivery_evidence_associations.sole).to have_attributes(revision: merged_sha, pull_request_id: pull_request.id)
    expect(client).not_to have_received(:update_issue)
    expect(authorization.completed_at).to be_nil
    expect(issue.reload).not_to be_closeout_resolved
  end

  # @spec PARTIAL-CLOSEOUT-063 PARTIAL-CLOSEOUT-077
  it "keeps ordinary evidence association closed to already-closed source issues" do
    execute
    unrelated = create(:issue, project:, github_state: "closed")

    expect do
      Issues::AssociateSharedDeliveryEvidence.call(issue: unrelated, pull_request:, actor: owner)
    end.to raise_error(ArgumentError, "An open source issue is required")
    expect(unrelated.shared_delivery_evidence_associations).to be_empty
  end

  # @spec AUTO-MERGE-024 PARTIAL-CLOSEOUT-077
  it "refuses closed-source recovery after the authorizing owner loses permission" do
    authorization
    pr.merged = true
    pr.state = "closed"
    issue.update!(github_state: "closed")
    owner.account_membership_for(owner.account).update!(role: :member)

    expect(execute).to eq(:authority_changed)
    expect(issue.shared_delivery_evidence_associations).to be_empty
    expect(authorization.reload.completed_at).to be_nil
    expect(client).not_to have_received(:update_issue)
  end

  # @spec PARTIAL-CLOSEOUT-077
  it "does not turn externally observed closure with incomplete criteria into acceptance" do
    execute
    complete_audit(unmet: DesignDeliveryAuthorization::DESIGN_SCOPE_CRITERION)
    issue.update!(github_state: "closed", closed_at: Time.current)
    allow(client).to receive(:issue).and_return(OpenStruct.new(title: issue.title, body: issue.body, state: "closed"))

    expect(execute).to eq(:externally_closed)
    expect(authorization.reload.completed_at).to be_nil
    expect(issue.reload).not_to be_closeout_resolved
    expect(client).not_to have_received(:update_issue)
  end

  # @spec PARTIAL-CLOSEOUT-077
  it "rechecks revocation while reconciling a provider-observed closure" do
    execute
    complete_audit
    issue.update!(github_state: "closed", closed_at: Time.current)
    allow(client).to receive(:issue) do
      authorization.update!(revoked_at: Time.current) if issue.reload.closeout_closing?
      OpenStruct.new(title: issue.title, body: issue.body, state: "closed")
    end

    expect(execute).to eq(:authorization_changed)
    expect(authorization.reload.completed_at).to be_nil
    expect(issue.reload).not_to be_closeout_resolved
    expect(client).not_to have_received(:update_issue)
  end

  # @spec AUTO-MERGE-024 PARTIAL-CLOSEOUT-077
  it "preserves a new human review hold after merge and before closure" do
    execute
    complete_audit
    pr.labels = [ OpenStruct.new(name: "paid-hold-review") ]

    expect(execute).to eq(:authority_changed)
    expect(authorization.reload.completed_at).to be_nil
    expect(issue.reload.github_state).to eq("open")
    expect(client).not_to have_received(:update_issue)
  end
end
