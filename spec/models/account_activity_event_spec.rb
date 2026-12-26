# frozen_string_literal: true

require "rails_helper"

RSpec.describe AccountActivityEvent do
  describe "repair-intent audit evidence" do
    let(:project) { create(:project) }

    # @spec ISSUE-REOPEN-REVIEW-006
    it "prevents removing scope evidence or deleting its audit record" do
      scope = { "version" => 1, "digest" => "0" * 64 }
      event = described_class.create!(account: project.account, action: "issue.updated",
        metadata: { "reopen_review" => "scanner_publication", "reopen_review_scope" => scope })

      expect { event.update!(metadata: {}) }.to raise_error(ActiveRecord::ReadOnlyRecord)
      expect { event.destroy! }.to raise_error(ActiveRecord::ReadOnlyRecord)
      expect(event.reload.metadata).to include("reopen_review_scope" => scope)
    end

    # @spec ISSUE-REOPEN-REVIEW-006
    it "does not change ordinary audit records with legacy non-object metadata" do
      event = described_class.create!(account: project.account, action: "issue.updated", metadata: [ "legacy" ])

      expect { event.update!(metadata: { "note" => "ordinary update" }) }.not_to raise_error
      expect(event.reload.metadata).to eq("note" => "ordinary update")
    end
  end

  describe "source-closure recovery request taxonomy" do
    # @spec PARTIAL-CLOSEOUT-065
    it "registers the accepted-request audit action as a run event" do
      expect(described_class::ACTION_CATEGORIES).to include(
        "agent_run.source_closure_recovery_requested" => "run"
      )
    end
  end

  describe "dependabot enablement audit taxonomy" do
    # @spec DEPENDABOT-COVERAGE-002
    it "registers the enablement outcomes as project events" do
      expect(described_class::ACTION_CATEGORIES).to include(
        "project.dependabot_alerts_enabled" => "project",
        "project.dependabot_alerts_enablement_failed" => "project"
      )
    end
  end

  describe "posture-selection audit immutability" do
    let(:account) { create(:account) }
    let(:event) do
      described_class.create!(
        account: account,
        action: "project_delegation.posture_selected",
        metadata: { "level" => "bounded_delivery", "revision" => 1 }
      )
    end

    # @spec PROJECT-DELEGATION-001
    it "rejects updates after the event is persisted" do
      event.metadata["revision"] = 2

      expect { event.save! }.to raise_error(ActiveRecord::ReadOnlyRecord)
      expect(event.reload.metadata).to include("revision" => 1)
    end

    # @spec PROJECT-DELEGATION-001
    it "rejects deletion after the event is persisted" do
      expect { event.destroy! }.to raise_error(ActiveRecord::ReadOnlyRecord)
      expect(described_class.exists?(event.id)).to be(true)
    end

    # @spec PROJECT-DELEGATION-001
    it "rejects updates that bypass the model instance" do
      event
      expect_db_rejection(/append-only/) do
        described_class.where(id: event.id).update_all(metadata: { revision: 2 })
      end
      expect(event.reload.metadata).to include("revision" => 1)
    end

    # @spec PROJECT-DELEGATION-001
    it "rejects deletes that bypass the model instance" do
      event
      expect_db_rejection(/append-only/) do
        described_class.where(id: event.id).delete_all
      end
      expect(described_class.exists?(event.id)).to be(true)
    end

    # @spec PROJECT-DELEGATION-001
    it "protects rollback events from direct database mutation" do
      rollback = described_class.create!(
        account: account,
        action: "project_delegation.rollback",
        metadata: { "level" => "conservative", "revision" => 2 }
      )

      expect_db_rejection(/append-only/) do
        described_class.where(id: rollback.id).update_all(metadata: { "revision" => 3 })
      end
      expect_db_rejection(/append-only/) do
        described_class.where(id: rollback.id).delete_all
      end
      expect(rollback.reload.metadata).to include("revision" => 2)
    end

    # @spec PROJECT-DELEGATION-003
    it "protects action-evaluation receipts from direct database mutation" do
      evaluation = described_class.create!(
        account: account,
        action: "project_delegation.action_evaluated",
        metadata: { "action" => "technical_stop_recovery", "result" => "permitted" }
      )

      expect_db_rejection(/append-only/) do
        described_class.where(id: evaluation.id).update_all(metadata: { "result" => "blocked" })
      end
      expect_db_rejection(/append-only/) do
        described_class.where(id: evaluation.id).delete_all
      end
      expect(evaluation.reload.metadata).to include("result" => "permitted")
    end
  end

  describe ".actions_for_category" do
    it "returns actions for a given category" do
      project_actions = described_class.actions_for_category("project")
      expect(project_actions).to include("project.created", "project.updated", "project.deleted")
    end

    it "returns empty array for unknown category" do
      expect(described_class.actions_for_category("nonexistent")).to eq([])
    end
  end

  describe ".ransackable_attributes" do
    it "allowlists the audit log filter fields" do
      expect(described_class.ransackable_attributes).to contain_exactly(
        "action",
        "actor_id",
        "created_at",
        "id",
        "metadata",
        "subject_id",
        "subject_type",
        "updated_at"
      )
    end
  end

  describe ".ransackable_associations" do
    it "allowlists actor lookups for audit log filtering" do
      expect(described_class.ransackable_associations).to eq([ "actor" ])
    end
  end

  describe "#category" do
    it "returns the category for a known action" do
      event = described_class.new(action: "project.created")
      expect(event.category).to eq("project")
    end

    it "returns other for unknown action" do
      event = described_class.new(action: "custom.action")
      expect(event.category).to eq("other")
    end
  end

  describe "#description" do
    it "renders a human-friendly invitation message" do
      event = described_class.new(action: "membership.invited", metadata: {
        "email" => "person@example.com",
        "role" => "admin"
      })

      expect(event.description).to eq("Invited person@example.com as admin")
    end

    it "falls back to unknown values when metadata is missing" do
      event = described_class.new(action: "membership.role_changed", metadata: {})

      expect(event.description).to eq("Changed unknown from unknown to unknown")
    end

    it "describes project creation" do
      event = described_class.new(action: "project.created", metadata: { "name" => "my-repo" })
      expect(event.description).to eq("Created project my-repo")
    end

    it "describes project update" do
      event = described_class.new(action: "project.updated", metadata: { "name" => "my-repo" })
      expect(event.description).to eq("Updated project my-repo")
    end

    it "describes project deletion" do
      event = described_class.new(action: "project.deleted", metadata: { "name" => "my-repo" })
      expect(event.description).to eq("Deleted project my-repo")
    end

    it "describes runner creation" do
      event = described_class.new(action: "runner.created", metadata: { "runner_name" => "Claude" })
      expect(event.description).to eq("Added Claude runner")
    end

    it "describes agent run creation" do
      event = described_class.new(action: "agent_run.created", metadata: {
        "agent_run_id" => 42, "project_name" => "my-repo"
      })
      expect(event.description).to eq("Created agent run #42 on my-repo")
    end

    it "describes agent run cancellation" do
      event = described_class.new(action: "agent_run.cancelled", metadata: { "agent_run_id" => 42 })
      expect(event.description).to eq("Cancelled agent run #42")
    end

    it "describes agent run retry" do
      event = described_class.new(action: "agent_run.retried", metadata: {
        "agent_run_id" => 42, "new_agent_run_id" => 99
      })
      expect(event.description).to eq("Retried agent run #42 -> #99")
    end

    it "describes issue search audit events" do
      event = described_class.new(action: "search_issues.executed", metadata: {
        "project_name" => "paid", "query" => "duplicate"
      })
      expect(event.description).to eq("Searched paid issues for duplicates")
    end

    it "describes project delegation rollbacks with revision context" do # @spec PROJECT-DELEGATION-006
      event = described_class.new(action: "project_delegation.rollback", metadata: {
        "level" => "conservative", "project_name" => "paid", "revision" => 3
      })

      expect(event.description).to eq("Selected the conservative delegation posture for paid (revision 3)")
    end

    it "describes prompt approval" do
      event = described_class.new(action: "prompt_version.approved", metadata: {
        "prompt_slug" => "my-prompt", "version" => 3
      })
      expect(event.description).to eq("Approved prompt my-prompt v3")
    end

    it "describes prompt rejection" do
      event = described_class.new(action: "prompt_version.rejected", metadata: {
        "prompt_slug" => "my-prompt", "version" => 3
      })
      expect(event.description).to eq("Rejected prompt my-prompt v3")
    end

    it "describes auth sign in" do
      event = described_class.new(action: "auth.sign_in")
      expect(event.description).to eq("Signed in")
    end

    it "describes password change" do
      event = described_class.new(action: "auth.password_changed")
      expect(event.description).to eq("Changed password")
    end

    it "falls back to humanized action for unknown actions" do
      event = described_class.new(action: "custom.event")
      expect(event.description).to eq("Custom.event")
    end
  end

  describe "#detail_lines" do
    it "returns changed fields for project updates" do
      event = described_class.new(action: "project.updated", metadata: { "changed_fields" => %w[name owner] })
      expect(event.detail_lines).to eq([ "Name changed", "Owner changed" ])
    end

    it "returns notes for prompt approval" do
      event = described_class.new(action: "prompt_version.approved", metadata: { "notes" => "LGTM" })
      expect(event.detail_lines).to eq([ "Notes: LGTM" ])
    end

    it "returns notes for prompt rejection" do
      event = described_class.new(action: "prompt_version.rejected", metadata: { "notes" => "Needs work" })
      expect(event.detail_lines).to eq([ "Notes: Needs work" ])
    end

    it "returns empty array for run events" do
      event = described_class.new(action: "agent_run.created")
      expect(event.detail_lines).to eq([])
    end

    it "returns query details for issue search audit events" do
      event = described_class.new(action: "search_issues.executed", metadata: {
        "query" => "duplicate", "state" => "open"
      })
      expect(event.detail_lines).to eq([ "Query: duplicate (state: open)" ])
    end

    it "returns posture details for project delegation rollbacks" do # @spec PROJECT-DELEGATION-006
      event = described_class.new(action: "project_delegation.rollback", metadata: {
        "previous_level" => "bounded_delivery", "enabled_action_classes" => []
      })

      expect(event.detail_lines).to eq([
        "Previous posture: bounded delivery",
        "Enabled action classes: none"
      ])
    end
  end

  describe "scopes" do
    let(:account) { Account.create!(name: "test-acct", plan: "free") }

    it "filters by action" do
      account.account_activity_events.create!(action: "project.created")
      account.account_activity_events.create!(action: "runner.created")

      expect(account.account_activity_events.by_action("project.created").count).to eq(1)
    end

    it "filters by category" do
      account.account_activity_events.create!(action: "project.created")
      account.account_activity_events.create!(action: "runner.created")
      account.account_activity_events.create!(action: "membership.invited", metadata: { email: "a@b.com" })

      expect(account.account_activity_events.by_category("project").count).to eq(1)
      expect(account.account_activity_events.by_category("runner").count).to eq(1)
      expect(account.account_activity_events.by_category("membership").count).to eq(1)
    end
  end

  private

  def expect_db_rejection(pattern)
    connection = ActiveRecord::Base.connection
    connection.execute("SAVEPOINT project_delegation_audit_rejection")
    expect { yield }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  ensure
    connection.execute("ROLLBACK TO SAVEPOINT project_delegation_audit_rejection")
    connection.execute("RELEASE SAVEPOINT project_delegation_audit_rejection")
  end
end
