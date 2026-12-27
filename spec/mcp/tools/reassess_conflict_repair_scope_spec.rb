# frozen_string_literal: true

require "rails_helper"

# @spec AUTO-MERGE-011
RSpec.describe Tools::ReassessConflictRepairScope do
  let(:account) { create(:account) }
  let(:user) { create(:user, :member, account:) }
  let(:session) { create(:chat_session, account:, created_by: user) }
  let(:project) { create(:project, account:) }
  let(:run) { create(:agent_run, :automatic, :failed, project:, focus: "merge_conflict", result_commit_sha: "a" * 40) }

  it "offers the same confirmed artifact-only action to MCP" do
    expect { described_class.new(user:, session:).call(agent_run_id: run.id, confirmed: true) }
      .to have_enqueued_job(ReassessConflictRepairScopeJob).with(run.id, requested_by_id: user.id)
    expect(run.reload.status).to eq("failed")
    expect(project.agent_runs.count).to eq(1)
  end

  context "with a proven post-push timeout" do
    before do
      origin = 5.minutes.ago
      issue = create(:issue, :pull_request, project:, github_number: 42)
      run.update!(issue:, source_pull_request_number: 42, status: "timeout", completed_at: origin + 120,
        external_metadata: { "pre_run_head_sha" => "pre-sha", "conflict_repair_scope_assessment" => {
          "status" => "unavailable", "base_sha" => "pre-sha",
          "integration_base_sha" => "base-sha", "head_sha" => run.result_commit_sha
        } })
      AgentRunPhase.record!(agent_run: run, phase_key: "run_agent", phase_group: "agent",
        started_at: origin, finished_at: origin + 60)
      AgentRunPhase.record!(agent_run: run, phase_key: "push_branch", phase_group: "post",
        started_at: origin + 65, finished_at: origin + 70)
      AgentRunPhase.record!(agent_run: run, phase_key: "complete_existing_pr_run", phase_group: "post",
        started_at: origin + 75, finished_at: origin + 100, status: "failed",
        metadata: { "scope_assessment_status" => "unavailable" })
    end

    it "queues only artifact reassessment while preserving the timeout" do
      expect { described_class.new(user:, session:).call(agent_run_id: run.id, confirmed: true) }
        .to have_enqueued_job(ReassessConflictRepairScopeJob).with(run.id, requested_by_id: user.id)

      expect(run.reload.status).to eq("timeout")
      expect(project.agent_runs.count).to eq(1)
    end

    it "refuses missing push evidence before queueing recovery" do
      run.agent_run_phases.find_by!(phase_key: "push_branch").destroy!

      expect { described_class.new(user:, session:).call(agent_run_id: run.id, confirmed: true) }
        .to raise_error(ArgumentError, /automatic conflict-repair artifact/)
      expect(ReassessConflictRepairScopeJob).not_to have_been_enqueued
    end
  end

  it "rejects a manual producer before queueing reassessment" do
    run.update!(trigger_type: "manual")

    expect { described_class.new(user:, session:).call(agent_run_id: run.id, confirmed: true) }
      .to raise_error(ArgumentError, /automatic conflict-repair artifact/)
    expect(ReassessConflictRepairScopeJob).not_to have_been_enqueued
  end
end
