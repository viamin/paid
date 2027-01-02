# frozen_string_literal: true

require "rails_helper"

RSpec.describe Tools::GetAgentRun do
  let(:account) { create(:account) }
  let(:user) { create(:user, :member, account: account) }
  let(:session) { create(:chat_session, account: account, created_by: user) }
  let(:tool) { described_class.new(user: user, session: session) }

  describe "#call" do
    # @spec FOCUSED-RUN-017 FOCUSED-RUN-018
    it "exposes confirmed reconciliation without changing the recorded run status" do
      run = create(:agent_run, project: create(:project, account: account), status: "no_output",
        error_message: "no_changes", source_pull_request_number: 42,
        external_metadata: { "review_thread_assessment" => {
          "status" => "authorized", "head_sha" => "head", "resolution" => {
            "head_sha" => "head", "resolved_thread_ids" => [ "thread_1" ], "failed_count" => 0
          }
        } })

      result = tool.call(agent_run_id: run.id)

      expect(result).to include(status: "no_output", error_message: "no_changes",
        review_reconciliation: { status: "resolved", resolved_count: 1, failed_count: 0 })
      expect(result.fetch(:existing_pr_outcome)).to include(git_changes: "none", agent_answer: "unknown", verification: "resolved")
    end

    # @spec CONTAINER-RUNTIME-092
    it "exposes uninspected retained work without changing timeout status" do
      run = create(:agent_run, :running, project: create(:project, account:), container_id: "owner")
      Containers::RetainFailedWorkspace.call(agent_run: run, container_id: "owner", reason: "timeout")
      run.update!(status: "timeout", completed_at: Time.current)

      result = tool.call(agent_run_id: run.id)

      expect(result[:status]).to eq("timeout")
      expect(result[:workspace_retention]).to include("active" => true, "inspection_status" => "pending",
        "workspace_volume" => "paid-workspace-#{run.id}")
    end

    it "returns agent run attributes" do
      run = create(:agent_run, :completed, :with_metrics, project: create(:project, account: account))

      result = tool.call(agent_run_id: run.id)

      expect(result).to include(
        id: run.id,
        project_id: run.project_id,
        issue_id: run.issue_id,
        status: "completed",
        goal: run.goal,
        agent_type: run.agent_type,
        pull_request_url: run.pull_request_url,
        source_pull_request_number: run.source_pull_request_number,
        expected_remote_head_sha: run.expected_remote_head_sha,
        iterations: run.iterations,
        tokens_input: run.tokens_input,
        tokens_output: run.tokens_output,
        cost_cents: run.cost_cents
      )
    end

    # @spec PARTIAL-CLOSEOUT-073
    it "exposes the bounded publication revision observation" do
      run = create(:agent_run, :running, project: create(:project, account: account), status: "waiting_recovery",
        reconciliation: { "source_closure_recovery" => {
          "failure_category" => "branch_mismatch", "revision_observation" => {
            "expected_head_sha" => "a" * 40, "observed_head_sha" => "b" * 40, "comparison" => "moved"
          }
        } })

      expect(tool.call(agent_run_id: run.id).dig(:source_closure_recovery, "revision_observation")).to eq(
        "expected_head_sha" => "a" * 40, "observed_head_sha" => "b" * 40, "comparison" => "moved"
      )
    end

    # @spec CONTAINER-RUNTIME-081
    it "exposes the recorded automatic review admission outcome" do
      state = { "version" => 1, "status" => "unavailable", "reason" => "compatible_image_unavailable" }
      run = create(:agent_run, project: create(:project, account: account), external_metadata: { "automatic_review_dependencies" => state })
      expect(tool.call(agent_run_id: run.id)[:prepared_review_admission]).to eq(state)
    end

    it "raises for runs outside the user's account" do
      other_run = create(:agent_run)

      expect { tool.call(agent_run_id: other_run.id) }
        .to raise_error(ActiveRecord::RecordNotFound)
    end

    # @spec MAINT-016 — maintenance context is inspectable through the same
    # authorized surface regardless of the rollout guard.
    it "includes the maintenance context for maintenance runs" do
      run = create(:agent_run, project: create(:project, account: account), goal: "maintenance",
        issue: nil, custom_prompt: "Audit workflow A", maintenance_guidance: "Audit workflow A",
        maintenance_objective: "unnecessary_code", maintenance_recipe_version: "1",
        maintenance_scope: "app/workflows/a.rb", maintenance_scope_kind: "named",
        maintenance_pinned_revision: "main", maintenance_limits: { "max_execution_seconds" => 7200 })
      MaintenanceReports::Persist.call(run:, completed_checks: [ { "name" => "prompt" } ])

      result = tool.call(agent_run_id: run.id)

      expect(result[:maintenance]).to include(
        objective: "unnecessary_code",
        recipe_version: "1",
        scope: "app/workflows/a.rb",
        scope_kind: "named",
        guidance: "Audit workflow A",
        pinned_revision: "main",
        report_only: true,
        report: include(outcome: "clean", completed_checks: [ { "name" => "prompt" } ])
      )
    end

    # @spec MAINT-016 MAINT-025 MAINT-043
    it "includes tool evidence source and analyzer provenance for maintenance findings" do
      run = create(:agent_run, project: create(:project, account: account), goal: "maintenance",
        issue: nil, custom_prompt: "Audit workflow A", maintenance_guidance: "Audit workflow A")
      MaintenanceReports::Persist.call(run:, findings: [ {
        category: "obsolete_behavior", claim: "WorkflowA uses a retired callback", symbols: [ "WorkflowA" ], locations: [],
        evidence_source: "tool", analyzer_provenance: { name: "debride", version: "1.14.0", configuration: "default" },
        verification_disposition: "unverified"
      } ])

      run.maintenance_report.finding_occurrences.sole.maintenance_finding.dismiss!(reason: "Intentional compatibility callback")

      result = tool.call(agent_run_id: run.id)

      expect(result.dig(:maintenance, :report, :findings, 0, :analyzer_provenance))
        .to eq("name" => "debride", "version" => "1.14.0", "configuration" => "default")
      expect(result.dig(:maintenance, :report, :findings, 0)).to include(
        evidence_source: "tool", observed_status: "open", status: "dismissed",
        dismissal_reason: "Intentional compatibility callback"
      )
    end

    it "omits maintenance fields for non-maintenance runs" do
      run = create(:agent_run, project: create(:project, account: account))

      expect(tool.call(agent_run_id: run.id)).not_to include(:maintenance)
    end

    # @spec REVIEW-RESULT-004
    it "includes the sanitized review-execution receipt for review runs" do
      run = create(:agent_run, :review_goal, project: create(:project, account: account),
        review_execution_diagnostics: {
          "selected_execution_route" => "codex", "agent_result_category" => "completed",
          "publication_attempted" => true, "publication_outcome" => "upstream_error",
          "publication_http_status" => 500,
          "publication_error_class" => "ActiveRecord::PendingMigrationError",
          "release_condition" => "Verify container repair before normal admission",
          "untrusted" => "must not be exposed"
        })

      result = tool.call(agent_run_id: run.id)

      expect(result[:review_execution_diagnostics]).to eq(
        "selected_execution_route" => "codex", "agent_result_category" => "completed",
        "publication_attempted" => true, "publication_outcome" => "upstream_error",
        "publication_http_status" => 500,
        "publication_error_class" => "ActiveRecord::PendingMigrationError",
        "release_condition" => "Verify container repair before normal admission"
      )
    end

    it "reuses the authorized run lookup during perform" do
      run = create(:agent_run, project: create(:project, account: account))
      scope = instance_double(ActiveRecord::Relation)

      allow(tool).to receive(:policy_scope).with(AgentRun).and_return(scope)
      expect(scope).to receive(:find).once.with(run.id).and_return(run)

      tool.call(agent_run_id: run.id)
    end
  end
end
