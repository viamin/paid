# frozen_string_literal: true

require "rails_helper"
require "ostruct"

# The user-facing surface is an authenticated MCP action; no browser is involved.
RSpec.describe "Delegated design delivery", system_driver: :rack_test, type: :system do
  include_context "with design delivery"
  let(:authorization) { DesignDeliveryAuthorization.find_by!(issue:, revoked_at: nil) }

  # @spec AUTO-MERGE-022 AUTO-MERGE-023 PARTIAL-CLOSEOUT-075
  it "finishes a five-criterion design after one explicit owner decision" do
    grant = approve_delivery

    DesignDeliveryJob.perform_now(project.id, grant.id)
    expect(issue.agent_runs.where(goal: "analyze_issue").count).to eq(1)
    expect(issue.reload.github_state).to eq("open")
    dependent = create(:issue, project:, labels: [ "paid-automation" ])
    IssueDependency.create!(issue: dependent, depends_on_issue: issue)
    project.update!(auto_pick_enabled: true, auto_enhance_enabled: true)
    expect(Issues::EnqueueEligible.call(dependent, project:)).to be_nil
    complete_audit
    2.times { DesignDeliveryJob.perform_now(project.id, grant.id) }

    expect(issue.reload).to be_closeout_resolved
    expect(client).to have_received(:merge_pull_request).once
    expect(client).to have_received(:update_issue).once
    2.times { Issues::EnqueueEligible.call(dependent.reload, project:) }
    expect(dependent.agent_runs.count).to eq(1)
    expect(dependent.agent_runs.sole.goal).to eq("analyze_issue")
    expect(project.reload.auto_merge_mode).to eq("off")
  end

  def approve_delivery
    criteria = [ "Document the API", "Document data ownership", "Document failure recovery",
      "Document authorization", "Document rollout" ]
    issue.update!(body: criteria.join("\n"))
    allow(client).to receive_messages(issue: OpenStruct.new(title: issue.title, body: issue.body, state: "open"), uncached: client)
    allow(GithubClient).to receive(:new).and_return(client)
    session = create(:chat_session, account: owner.account, created_by: owner, project:)
    tool = Tools::ManageDesignDelivery.new(user: owner, session:)
    result = tool.call(project_id: project.id, issue_id: issue.id, pull_request_id: pull_request.id,
      action: "approve", delivery_kind: "design", confirmed: true, head_sha: head,
      intent_revision: PartialCloseouts::Assessment.intent_revision_for(issue), criteria:)
    DesignDeliveryAuthorization.find(result.fetch(:id))
  end
end
