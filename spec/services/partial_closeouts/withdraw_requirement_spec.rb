# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::WithdrawRequirement do # @spec PARTIAL-CLOSEOUT-072
  include_context "with stable auto-pick project"

  let(:issue) { create(:issue, project:, github_state: "open") }
  let(:actor) { project.effective_owner }
  let(:identity) { "reference-evaluation" }
  let(:occurrence) { { "identity" => identity, "criterion" => "Optional human evaluation" } }
  let(:notification) do
    create(:notification, :error, account: project.account, subject: issue,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      metadata: { "prerequisites" => [ occurrence ] })
  end
  let(:revision) { PartialCloseouts::Assessment.intent_revision_for(issue) }

  before { actor.add_role(:owner, project.account) }

  def withdraw(**overrides)
    described_class.call(notification:, actor:, prerequisite_identity: identity,
      expected_intent_revision: revision, reason: "Human reference feedback is optional", **overrides)
  end

  it "audits withdrawal and re-enqueues without accepting or closing the source" do
    notification
    expect { withdraw }.to change { issue.agent_runs.where(status: "queued").count }.by(1)

    expect(notification.reload).not_to be_active
    expect(notification.metadata.fetch("prerequisites")).to be_empty
    expect(notification.metadata.fetch("withdrawn_prerequisites").sole).to include(occurrence)
    audit = AccountActivityEvent.find(notification.metadata.dig("owner_decision", "audit_event_id"))
    expect(audit.actor).to eq(actor)
    expect(audit.subject).to eq(issue)
    expect(issue.reload.github_state).to eq("open")
    expect(issue.agent_runs.where("reconciliation ? 'assessment'")).not_to exist
  end

  it "preserves the other occurrences and their admission hold" do
    other = { "identity" => "other", "criterion" => "Independent existing requirement" }
    notification.update!(metadata: { "prerequisites" => [ occurrence, other ] })

    result = withdraw

    expect(result).to have_attributes(outcome: :still_blocked, remaining_occurrences: 1)
    expect(notification.reload).to be_active
    expect(notification.metadata.fetch("prerequisites")).to eq([ other ])
    expect(issue.agent_runs.where(status: "queued")).not_to exist
    expect(Automation::Strategies::AutoPick::DefaultCandidateSource.eligible_scope(project)).not_to include(issue)
  end

  it "rechecks scheduling after a generic resolution" do
    notification.update!(resolved_at: Time.current)
    expect { withdraw }.to change { issue.agent_runs.where(status: "queued").count }.by(1)
  end

  it "rejects a bare release marker" do
    expect {
      notification.update!(resolved_at: Time.current,
        metadata: notification.metadata.merge("released_by" => "owner_requirement_withdrawn"))
    }.to raise_error(ActiveRecord::RecordInvalid)
    expect(notification.reload).to be_active
  end

  it "rejects an actor from another account" do
    outsider = create(:user)
    expect { withdraw(actor: outsider) }.to raise_error(Pundit::NotAuthorizedError)
    expect(notification.reload).to be_active
  end

  it "rejects stale intent without recording a withdrawal" do
    original = revision
    issue.update!(body: "A changed requirement")
    expect { withdraw(expected_intent_revision: original) }.to raise_error(ArgumentError, /intent changed/)
    expect(notification.reload.metadata).not_to have_key("withdrawn_prerequisites")
  end

  it "rejects an unknown occurrence without changing other requirements" do
    expect { withdraw(prerequisite_identity: "missing") }.to raise_error(ArgumentError, /occurrence/)
    expect(notification.reload.metadata.fetch("prerequisites")).to eq([ occurrence ])
  end

  it "does not admit a duplicate or duplicate the audit on repeated delivery" do
    withdraw
    expect { withdraw }.not_to change(AccountActivityEvent, :count)
    expect(issue.agent_runs.where(status: "queued").count).to eq(1)
  end

  it "reports an already released notification without recording a withdrawal" do
    notification.update!(resolved_at: Time.current, metadata: notification.metadata.merge(
      "released_by" => "reconciled_attribution", "released_at" => Time.current.iso8601
    ))

    result = withdraw

    expect(result).to have_attributes(outcome: :already_released, remaining_occurrences: 1)
    expect(notification.reload.metadata).not_to have_key("withdrawn_prerequisites")
  end

  it "does not let a valid receipt release a different notification" do
    withdraw
    other = create(:issue, project:, github_state: "open")
    unrelated = create(:notification, :error, account: project.account, subject: other,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
      metadata: { "prerequisites" => [ occurrence ] })

    expect {
      unrelated.update!(resolved_at: Time.current, metadata: notification.reload.metadata)
    }.to raise_error(ActiveRecord::RecordInvalid)
    expect(unrelated.reload).to be_active
  end

  it "does not reuse an old withdrawal receipt for a new occurrence" do
    withdraw
    receipt = notification.reload.metadata
    notification.update!(resolved_at: nil, metadata: {
      "prerequisites" => [ { "identity" => "new-requirement", "criterion" => "New prerequisite" } ]
    })

    expect {
      notification.update!(resolved_at: Time.current, metadata: receipt)
    }.to raise_error(ActiveRecord::RecordInvalid)
    expect(notification.reload).to be_active
  end

  it "rolls back the audit if recording the withdrawal fails" do
    notification
    allow(notification).to receive(:update!).and_raise(ActiveRecord::RecordInvalid.new(notification))
    expect {
      expect { withdraw }.to raise_error(ActiveRecord::RecordInvalid)
    }.not_to change(AccountActivityEvent, :count)
  end

  it "rejects a same-account member without owner authority" do
    member = create(:user, account: project.account)
    member.add_role(:member, project.account)
    expect { withdraw(actor: member) }.to raise_error(Pundit::NotAuthorizedError)
    expect(notification.reload).to be_active
  end

  it "withdraws mixed requirements one at a time" do
    other = { "identity" => "other", "criterion" => "Independent existing requirement" }
    notification.update!(metadata: { "prerequisites" => [ occurrence, other ] })
    withdraw
    withdraw(prerequisite_identity: "other")

    expect(notification.reload).not_to be_active
    expect(notification.metadata.fetch("withdrawn_prerequisites").map { |item| item["identity"] }).to eq([ identity, "other" ])
    expect(issue.agent_runs.where(status: "queued").count).to eq(1)
  end

  it "upgrades a legacy occurrence before recording its withdrawal" do
    notification.update!(metadata: { "prerequisite_identity" => identity })
    withdraw

    expect(notification.reload).not_to be_active
    expect(notification.metadata.fetch("withdrawn_prerequisites").sole["identity"]).to eq(identity)
  end
end
