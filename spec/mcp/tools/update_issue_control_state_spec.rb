# frozen_string_literal: true

require "rails_helper"

RSpec.describe Tools::UpdateIssueControlState do
  let(:account) { create(:account) }
  let(:owner) { create(:user, :owner, account:) }
  let(:project) { create(:project, account:, label_integration_mode: "ignored") }
  let(:session) { create(:chat_session, account:, created_by: owner, project:) }
  let(:issue) { create(:issue, project:) }

  def call(action:, **kwargs)
    described_class.new(user: owner, session:).call(
      project_id: project.id, issue_id: issue.id, action:, confirmed: true, **kwargs
    )
  end

  it "persists ignored-mode auto-pick exclusion and priority" do # @spec LABEL-CONTROL-002 LABEL-CONTROL-003
    call(action: "exclude_from_auto_pick", reason: "Awaiting product decision")
    call(action: "set_priority", priority: "P1")

    expect(issue.reload).to have_attributes(auto_pick_excluded_reason: "Awaiting product decision", control_priority: "P1")
  end

  it "sets and clears ignored-mode pull request merge controls" do # @spec LABEL-CONTROL-002 LABEL-CONTROL-004
    call(action: "skip_auto_merge")
    call(action: "hold_for_review")

    expect(issue.reload).to have_attributes(skip_auto_merge: true, hold_for_review: true)

    call(action: "allow_auto_merge")
    call(action: "release_review_hold")

    expect(issue.reload).to have_attributes(skip_auto_merge: false, hold_for_review: false)
  end

  it "rejects a control action outside ignored mode" do # @spec LABEL-CONTROL-001
    project.update!(label_integration_mode: "read_only")

    expect { call(action: "pause") }.to raise_error(ArgumentError, /ignored label mode/)
  end

  describe "dismiss_escalation" do
    let(:issue) do
      create(:issue, :pull_request, project:, pr_review_phase: "escalated",
        pr_escalation_reason: Issue::PR_ESCALATION_REASON_FAILURE_STREAK,
        labels: [ "paid-escalated" ])
    end

    def stub_live_pr_fetch(draft:)
      stub_request(:get, %r{https://api\.github\.com/repos/.+/pulls/\d+})
        .to_return(status: 200,
          body: JSON.dump("number" => issue.github_number, "state" => "open", "draft" => draft,
            "head" => { "sha" => "abc123" }, "base" => { "sha" => "base123" }),
          headers: { "Content-Type" => "application/json" })
    end

    before do
      stub_request(:delete, %r{https://api\.github\.com/repos/.+/issues/\d+/labels/paid-escalated})
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })
    end

    it "returns a live-draft pull request to the restarted phase" do # @spec PR-ESCALATION-034
      stub_live_pr_fetch(draft: true)

      call(action: "dismiss_escalation")

      expect(issue.reload.pr_review_phase).to eq("restarted")
      expect(issue.reload.pr_escalation_reason).to be_nil
    end

    it "surfaces an unavailable draft state as a refused dismissal" do # @spec PR-ESCALATION-034
      stub_request(:get, %r{https://api\.github\.com/repos/.+/pulls/\d+})
        .to_return(status: 502, body: "{}", headers: { "Content-Type" => "application/json" })

      expect { call(action: "dismiss_escalation") }
        .to raise_error(ArgumentError, /draft_state_unavailable/)

      expect(issue.reload.pr_review_phase).to eq("escalated")
      expect(issue.reload.pr_escalation_reason).to eq(Issue::PR_ESCALATION_REASON_FAILURE_STREAK)
    end
  end
end
