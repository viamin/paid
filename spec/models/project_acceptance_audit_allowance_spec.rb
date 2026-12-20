# frozen_string_literal: true

require "rails_helper"

RSpec.describe Project do
  let(:account) { create(:account) }
  let(:owner) { create(:user, :owner, account:) }
  let(:project) { create(:project, account:, created_by: owner, auto_pick_enabled: true) }
  let(:issue) { create(:issue, project:, github_state: "open", paid_state: "completed") }

  def failed_audit
    result = Issues::RequestAcceptanceAudit.call(issue:, actor: owner)
    expect(result).to be_success
    result.agent_run.tap do |run|
      run.update!(status: "failed", completed_at: 2.hours.ago,
        reconciliation: { "acceptance_audit_failure" => { "category" => "transport_error" } })
    end
  end

  describe "project configuration" do
    # @spec PARTIAL-CLOSEOUT-CONFIG-001
    it "defaults existing projects to five total attempts without storing an override" do
      expect(project.acceptance_audit_max_attempts).to be_nil
      expect(project.reload.effective_acceptance_audit_max_attempts).to eq(5)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-001
    it "keeps project overrides independent" do
      other_project = create(:project, account:, acceptance_audit_max_attempts: 2)
      project.update!(acceptance_audit_max_attempts: 7)
      expect(other_project.reload.effective_acceptance_audit_max_attempts).to eq(2)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-001
    it "uses a positive override and restores the default when cleared" do
      project.update!(acceptance_audit_max_attempts: 7)
      expect(project.reload.effective_acceptance_audit_max_attempts).to eq(7)
      project.update!(acceptance_audit_max_attempts: nil)
      expect(project.reload.effective_acceptance_audit_max_attempts).to eq(5)
    end

    [ 0, -1, 1.5, "not-a-number" ].each do |value|
      # @spec PARTIAL-CLOSEOUT-CONFIG-001
      it "rejects an invalid maximum of #{value.inspect}" do
        project.assign_attributes(acceptance_audit_max_attempts: value)
        expect(project).not_to be_valid
        expect(project.errors[:acceptance_audit_max_attempts]).to be_present
      end
    end
  end

  describe "shared retry admission" do
    before do
      create(:issue, :pull_request, project:, parent_issue: issue, github_number: 12,
        github_state: "closed", pr_review_phase: "merged")
    end

    # @spec PARTIAL-CLOSEOUT-056 PARTIAL-CLOSEOUT-CONFIG-004
    it "allows the fourth attempt by default and reports the five-attempt limit" do
      3.times { failed_audit }
      result = PartialCloseouts::AutoAudit.call(issue:)
      expect(result).to be_scheduled
      expect(issue.agent_runs.count).to eq(4)
      state = PartialCloseouts::AutoAudit.retry_state(issue)
      expect(state.max_attempts).to eq(5)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-004
    it "bounds direct operator requests at five without replenishing their shared allowance" do
      5.times { failed_audit }
      expect {
        result = Issues::RequestAcceptanceAudit.call(issue:, actor: owner)
        expect(result.code).to eq(:retry_exhausted)
        expect(result.message).to include("project's audit attempt limit", "attempt history is retained")
        expect(result.agent_run).to be_nil
      }.not_to change(AgentRun, :count)
      expect(PartialCloseouts::AutoAudit.retry_state(issue)).to have_attributes(
        attempts: 5, max_attempts: 5, code: :retry_exhausted)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-004
    it "uses persisted configuration even when the issue cached an older project" do
      run = failed_audit
      issue.project
      described_class.find(project.id).update!(acceptance_audit_max_attempts: 1)
      expect(PartialCloseouts::AutoAudit.call(issue:).code).to eq(:retry_exhausted)
      expect(AgentRuns::AcceptanceAuditRetryPolicy.new.assess(run).reason).to eq(:retry_budget_exhausted)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-003
    it "resumes after raising an exhausted limit without erasing prior operator attempts" do
      project.update!(acceptance_audit_max_attempts: 2)
      2.times { failed_audit }
      expect(PartialCloseouts::AutoAudit.call(issue:).code).to eq(:retry_exhausted)
      project.update!(acceptance_audit_max_attempts: 5)
      expect(PartialCloseouts::AutoAudit.call(issue:)).to be_scheduled
      expect(issue.agent_runs.count).to eq(3)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-003 PARTIAL-CLOSEOUT-CONFIG-004
    it "rechecks a decreased limit when a delayed retry claims its next attempt" do
      run = failed_audit
      project.update!(acceptance_audit_max_attempts: 1)
      expect { AcceptanceAuditRetryJob.perform_now(run.id, 2) }.not_to change(AgentRun, :count)
      expect(run.reload.status).to eq("failed")
      expect(PartialCloseouts::AutoAudit.retry_state(issue)).to have_attributes(
        attempts: 1, max_attempts: 1, code: :retry_exhausted)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-003
    it "preserves an already queued audit when the limit decreases" do
      run = Issues::RequestAcceptanceAudit.call(issue:, actor: owner).agent_run
      project.update!(acceptance_audit_max_attempts: 1)
      expect(run.reload.status).to eq("queued")
      expect { PartialCloseouts::AutoAudit.call(issue:) }.not_to change(AgentRun, :count)
      expect(run.reload.status).to eq("queued")
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-003
    it "does not replenish attempts after an issue-body edit" do
      project.update!(acceptance_audit_max_attempts: 2)
      2.times { failed_audit }
      issue.update!(body: "Updated intent for the same merged delivery")
      expect(PartialCloseouts::AutoAudit.call(issue:).code).to eq(:retry_exhausted)
      expect(issue.agent_runs.count).to eq(2)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-004
    it "loads only the newest audit when reporting retry state with a large configured allowance" do
      project.update!(acceptance_audit_max_attempts: 50)
      8.times { failed_audit }
      instantiated = 0
      subscriber = lambda do |event|
        instantiated += event.payload[:record_count] if event.payload[:class_name] == "AgentRun"
      end

      ActiveSupport::Notifications.subscribed(subscriber, "instantiation.active_record") do
        state = PartialCloseouts::AutoAudit.retry_state(issue)
        expect(state).to have_attributes(attempts: 8, max_attempts: 50)
      end
      expect(instantiated).to eq(1)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-004
    it "retains an authentication stop reason when a lowered limit is also exhausted" do
      run = failed_audit
      run.update!(reconciliation: { "acceptance_audit_failure" => { "category" => "authentication_unavailable" } })
      project.update!(acceptance_audit_max_attempts: 1)

      expect(AgentRuns::AcceptanceAuditRetryPolicy.new.assess(run).reason).to eq(:authentication_or_configuration)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-004
    it "retains a substantive verdict stop reason at the configured limit" do
      run = failed_audit
      run.update!(status: "completed", reconciliation: { "assessment" => { "gaps" => [] } })
      project.update!(acceptance_audit_max_attempts: 1)

      expect(AgentRuns::AcceptanceAuditRetryPolicy.new.assess(run).reason).to eq(:substantive_assessment_recorded)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-004
    it "does not retry a substantive assessment after increasing the limit" do
      run = failed_audit
      run.update!(status: "completed", reconciliation: { "assessment" => { "gaps" => [] } })
      project.update!(acceptance_audit_max_attempts: 8)
      expect(AgentRuns::AcceptanceAuditRetryPolicy.new.assess(run).reason)
        .to eq(:substantive_assessment_recorded)
    end
  end

  describe "settings tool" do
    let(:session) { create(:chat_session, account:, created_by: owner, project:) }

    def update_limit(value, user: owner)
      Tools::UpdateProjectSettings.new(user:, session:).call(
        project_id: project.id, settings: { "acceptance_audit_max_attempts" => value }, confirmed: true)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-002
    it "persists and returns the configured limit through the existing tool" do
      result = update_limit(7)
      expect(project.reload.acceptance_audit_max_attempts).to eq(7)
      expect(result[:acceptance_audit_max_attempts]).to eq(7)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-002
    it "clears the override and reports the effective default through the tool" do
      update_limit(7)
      result = update_limit(nil)
      expect(project.reload.acceptance_audit_max_attempts).to be_nil
      expect(result[:acceptance_audit_max_attempts]).to be_nil
      expect(result[:effective_acceptance_audit_max_attempts]).to eq(5)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-002
    it "cannot change the setting on a project from another tenant" do
      other_project = create(:project)
      expect {
        Tools::UpdateProjectSettings.new(user: owner, session:).call(
          project_id: other_project.id, settings: { "acceptance_audit_max_attempts" => 9 }, confirmed: true)
      }.to raise_error(ActiveRecord::RecordNotFound)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-002
    it "rejects an invalid tool update" do
      expect { update_limit(0) }.to raise_error(ActiveRecord::RecordInvalid)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-002
    it "does not allow a viewer to change the limit" do
      viewer = create(:user, :viewer, account:)
      expect { update_limit(7, user: viewer) }.to raise_error(Pundit::NotAuthorizedError)
    end
  end

  describe "settings form", type: :request do
    before do
      sign_in owner
      stub_request(:get, "https://api.github.com/repos/#{project.full_name}")
        .to_return(status: 200, body: { full_name: project.full_name, fork: false }.to_json,
          headers: { "Content-Type" => "application/json" })
      stub_request(:get, "https://api.github.com/repos/#{project.full_name}/contents/.paid/screenshots.yml")
        .to_return(status: 404, body: "{}", headers: { "Content-Type" => "application/json" })
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-002
    it "persists the same maximum through project settings" do
      patch project_path(project), params: { project: { acceptance_audit_max_attempts: 7 } }
      expect(response).to have_http_status(:redirect)
      expect(project.reload.acceptance_audit_max_attempts).to eq(7)
    end

    # @spec PARTIAL-CLOSEOUT-CONFIG-002
    it "rejects an invalid maximum without storing it" do
      patch project_path(project), params: { project: { acceptance_audit_max_attempts: 0 } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include('name="project[acceptance_audit_max_attempts]"')
      expect(project.reload.acceptance_audit_max_attempts).to be_nil
    end
  end
end
