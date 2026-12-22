# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Project closeout requirement withdrawals" do
  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, account:) }
  let(:project) { create(:project, account:, created_by: user, auto_pick_enabled: true, active: true) }
  let(:issue) { create(:issue, project:, github_state: "open") }
  let(:identity) { "reference-evaluation" }
  let(:occurrence) { { "identity" => identity, "criterion" => "Optional human evaluation" } }
  let(:notification) do
    create(:notification, :error, account:, subject: issue, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE,
      blocking: true, metadata: { "prerequisites" => [ occurrence ] })
  end

  before do
    allow(ProjectWorkflowManager).to receive(:start_polling)
    sign_in user
  end

  def withdrawal_params(**overrides)
    { notification_id: notification.id, prerequisite_identity: identity,
      expected_intent_revision: PartialCloseouts::Assessment.intent_revision_for(issue),
      reason: "Human reference feedback is optional",
      inbox_entry_id: "partial_closeout:#{issue.id}" }.merge(overrides)
  end

  it "requires an authenticated operator" do # @spec PARTIAL-CLOSEOUT-072
    sign_out user

    post project_closeout_requirement_withdrawals_path(project), params: withdrawal_params

    expect(response).to redirect_to(new_user_session_path)
  end

  it "withdraws a named occurrence through the project route" do # @spec PARTIAL-CLOSEOUT-072
    expect {
      post project_closeout_requirement_withdrawals_path(project), params: withdrawal_params
    }.to change { issue.agent_runs.where(status: "queued").count }.by(1)

    expect(response).to redirect_to(inbox_entry_path("partial_closeout:#{issue.id}"))
    expect(flash[:alert]).to be_nil
    expect(flash[:notice]).to eq("Requirement withdrawn. Scheduling admission was rechecked.")
    expect(notification.reload).not_to be_active
    expect(notification.metadata.fetch("withdrawn_prerequisites").sole).to include(occurrence)
    expect(issue.reload.github_state).to eq("open")
    audit = AccountActivityEvent.find(notification.metadata.dig("owner_decision", "audit_event_id"))
    expect(audit.actor).to eq(user)
  end

  it "preserves unrelated occurrences through the project route" do # @spec PARTIAL-CLOSEOUT-072
    other = { "identity" => "pilot-results", "criterion" => "Independent pilot" }
    notification.update!(metadata: { "prerequisites" => [ occurrence, other ] })

    post project_closeout_requirement_withdrawals_path(project), params: withdrawal_params

    expect(response).to redirect_to(inbox_entry_path("partial_closeout:#{issue.id}"))
    expect(flash[:alert]).to be_nil
    expect(flash[:notice]).to eq("Requirement withdrawn; 1 requirement(s) still block scheduling.")
    expect(notification.reload).to be_active
    expect(notification.metadata.fetch("prerequisites")).to eq([ other ])
  end

  it "alerts when scheduling was already released for another reason" do # @spec PARTIAL-CLOSEOUT-072
    notification.update!(resolved_at: Time.current, metadata: notification.metadata.merge(
      "released_by" => "reconciled_attribution", "released_at" => Time.current.iso8601
    ))

    post project_closeout_requirement_withdrawals_path(project), params: withdrawal_params

    expect(response).to redirect_to(inbox_entry_path("partial_closeout:#{issue.id}"))
    expect(flash[:notice]).to be_nil
    expect(flash[:alert]).to eq("Requirement was not withdrawn because scheduling was already released.")
    expect(notification.reload.metadata).not_to have_key("withdrawn_prerequisites")
  end

  it "returns a stale intent to the originating entry without withdrawing" do # @spec PARTIAL-CLOSEOUT-072
    post project_closeout_requirement_withdrawals_path(project),
      params: withdrawal_params(expected_intent_revision: "stale-revision")

    expect(response).to redirect_to(inbox_entry_path("partial_closeout:#{issue.id}"))
    expect(flash[:alert]).to include("intent changed")
    expect(notification.reload).to be_active
    expect(notification.metadata).not_to have_key("withdrawn_prerequisites")
  end

  it "returns a missing reason to the originating entry" do # @spec PARTIAL-CLOSEOUT-072
    post project_closeout_requirement_withdrawals_path(project), params: withdrawal_params(reason: " ")

    expect(response).to redirect_to(inbox_entry_path("partial_closeout:#{issue.id}"))
    expect(flash[:alert]).to include("reason is required")
    expect(notification.reload).to be_active
  end

  it "returns an unknown occurrence to the originating entry" do # @spec PARTIAL-CLOSEOUT-072
    post project_closeout_requirement_withdrawals_path(project), params: withdrawal_params(prerequisite_identity: "missing")

    expect(response).to redirect_to(inbox_entry_path("partial_closeout:#{issue.id}"))
    expect(flash[:alert]).to include("no longer current")
    expect(notification.reload.metadata.fetch("prerequisites")).to eq([ occurrence ])
  end

  it "does not accept a notification owned by another project" do # @spec PARTIAL-CLOSEOUT-072
    other_project = create(:project, account:, created_by: user)
    other_issue = create(:issue, project: other_project, github_state: "open")
    other_notification = create(:notification, :error, account:, subject: other_issue,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      metadata: { "prerequisites" => [ { "identity" => identity } ] })

    post project_closeout_requirement_withdrawals_path(project),
      params: withdrawal_params(notification_id: other_notification.id)

    expect(response).to redirect_to(inbox_entry_path("partial_closeout:#{issue.id}"))
    expect(flash[:alert]).to include("does not belong to this project")
    expect(other_notification.reload).to be_active
  end

  it "keeps the generic not-authorized response for a same-account member" do # @spec PARTIAL-CLOSEOUT-072
    member = create(:user, :member, account:)
    sign_out user
    sign_in member

    post project_closeout_requirement_withdrawals_path(project), params: withdrawal_params

    expect(response).to redirect_to(root_path)
    expect(flash[:alert]).to eq("You are not authorized to perform this action.")
    expect(notification.reload).to be_active
  end

  it "keeps the generic not-authorized response for an admin who is not the effective owner" do # @spec PARTIAL-CLOSEOUT-072
    admin = create(:user, :admin, account:)
    sign_out user
    sign_in admin

    post project_closeout_requirement_withdrawals_path(project), params: withdrawal_params

    expect(response).to redirect_to(root_path)
    expect(flash[:alert]).to eq("You are not authorized to perform this action.")
    expect(notification.reload).to be_active
  end

  it "falls back to the Inbox after withdrawing without an entry id" do # @spec PARTIAL-CLOSEOUT-072
    post project_closeout_requirement_withdrawals_path(project), params: withdrawal_params.except(:inbox_entry_id)

    expect(response).to redirect_to(inbox_path)
    expect(flash[:alert]).to be_nil
    expect(notification.reload).not_to be_active
  end

  it "does not duplicate the audit or admission on repeated delivery" do # @spec PARTIAL-CLOSEOUT-072
    post project_closeout_requirement_withdrawals_path(project), params: withdrawal_params

    expect {
      post project_closeout_requirement_withdrawals_path(project), params: withdrawal_params
    }.not_to change(AccountActivityEvent, :count)

    expect(flash[:alert]).to be_nil
    expect(issue.agent_runs.where(status: "queued").count).to eq(1)
  end
end
