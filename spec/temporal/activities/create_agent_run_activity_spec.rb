# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Activities::CreateAgentRunActivity do
  # @spec TEST-SUITE-017
  let_it_be(:project, refind: true) do
    TenantContext.with_system_access do
      owner = create(:user, :with_default_runner)
      create(:project, account: owner.account, created_by: owner, primary_language: "Ruby")
    end
  end
  let(:activity) { described_class.new }
  let(:issue) { create(:issue, project: project) }
  let(:claude_runner) { project.created_by.runners.find_by!(runner_key: "claude") }
  let(:codex_runner) do
    create(:runner, user: project.created_by, runner_key: "codex").tap do
      create(:runner_credential, account: project.account, created_by: project.created_by,
        runner_key: "codex", token: file_fixture("codex_auth_valid.json").read)
    end
  end

  # Persists the provisioning evidence (run container list plus a successful
  # database service declaration) that the capability contract requires before
  # database-dependent guidance or test commands are unlocked.
  def provision_database_service(agent_run, database_container)
    agent_run.update!(service_container_ids: [ database_container.id ])
    agent_run.record_service_declarations!(
      [ ExecutionRunners::ServiceDeclaration.new(
        name: "postgres", image: database_container.image, port: database_container.port, env: {}, type: :database
      ) ],
      container_ids: [ database_container.id ]
    )
  end

  def create_execution_policy(rules)
    create(:coordination_policy, :active,
      account: project.account, project: project,
      policy_type: "execution", policy_key: "agent_execution").tap do |policy|
      policy.current_version.update!(rules: rules)
    end
  end

  before do
    # Stub conversation_section_for so the activity does not make real HTTP
    # calls to fetch issue comments (blocked by WebMock). Individual tests
    # that exercise conversation section behavior override this stub.
    allow(Prompts::BuildForIssue).to receive(:conversation_section_for).and_return("")
  end

  describe "#execute" do
    # @spec TEMPORAL-ORCHESTRATION-009
    it "rejects a create_pr run for an issue awaiting clarification without changing its state" do
      issue.update!(
        paid_state: "needs_input",
        labels: [ project.enhance_issue_needs_input_label_name ],
        needs_input_questions: [ "Which users should receive the first rollout?" ]
      )

      expect {
        activity.execute(project_id: project.id, issue_id: issue.id, goal: "create_pr")
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("IssueAwaitingInput")
        expect(error.non_retryable).to be(true)
      }

      expect(issue.reload).to have_attributes(
        paid_state: "needs_input",
        labels: [ project.enhance_issue_needs_input_label_name ],
        needs_input_questions: [ "Which users should receive the first rollout?" ]
      )
    end

    # @spec TEMPORAL-ORCHESTRATION-009
    it "starts an unrelated run without changing an issue awaiting clarification" do
      issue.update!(
        paid_state: "needs_input",
        labels: [ project.enhance_issue_needs_input_label_name ],
        needs_input_questions: [ "Which users should receive the first rollout?" ]
      )

      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        goal: "review",
        source_pull_request_number: 42
      )

      expect(result[:agent_run_id]).to be_present
      expect(issue.reload).to have_attributes(
        paid_state: "needs_input",
        labels: [ project.enhance_issue_needs_input_label_name ],
        needs_input_questions: [ "Which users should receive the first rollout?" ]
      )
    end

    # @spec TEMPORAL-ORCHESTRATION-009
    # When the analyzer has already confirmed the issue is actionable via
    # `last_analyzer_sufficient_context: true`, a stale `needs_input_questions`
    # payload from an earlier round must not block the follow-up `create_pr`
    # queue — the analyzer's verdict is authoritative when it has confirmed
    # the question is answered. The paid_state: "needs_input" / needs-input
    # label checks remain authoritative: a fresh unanswered round still
    # gates the issue (#4196).
    it "starts a create_pr run when the analyzer verdict confirmed sufficient context even though needs_input_questions is stored" do
      issue.update!(
        needs_input_questions: [ "Which users should receive the first rollout?" ],
        last_analyzer_sufficient_context: true,
        last_analyzed_at: 1.minute.ago
      )

      expect {
        activity.execute(project_id: project.id, issue_id: issue.id, goal: "create_pr")
      }.not_to raise_error
    end

    it "still rejects a create_pr run when the analyzer verdict was sufficient context but the issue is still in needs_input paid_state" do
      issue.update!(
        paid_state: "needs_input",
        labels: [ project.enhance_issue_needs_input_label_name ],
        needs_input_questions: nil,
        last_analyzer_sufficient_context: true,
        last_analyzed_at: 1.minute.ago
      )

      expect {
        activity.execute(project_id: project.id, issue_id: issue.id, goal: "create_pr")
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("IssueAwaitingInput")
      }
    end

    it "still rejects a create_pr run when the analyzer verdict was sufficient context but the needs-input label is set" do
      issue.update!(
        paid_state: "new",
        labels: [ project.enhance_issue_needs_input_label_name ],
        needs_input_questions: nil,
        last_analyzer_sufficient_context: true,
        last_analyzed_at: 1.minute.ago
      )

      expect {
        activity.execute(project_id: project.id, issue_id: issue.id, goal: "create_pr")
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("IssueAwaitingInput")
      }
    end

    it "still rejects a create_pr run when there is no analyzer verdict yet but needs_input_questions is stored" do
      issue.update!(
        needs_input_questions: [ "Which users should receive the first rollout?" ],
        last_analyzer_sufficient_context: nil,
        last_analyzed_at: nil
      )

      expect {
        activity.execute(project_id: project.id, issue_id: issue.id, goal: "create_pr")
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("IssueAwaitingInput")
      }
    end

    it "creates an agent run for the project and issue" do
      result = activity.execute(project_id: project.id, issue_id: issue.id)

      expect(result[:agent_run_id]).to be_present
      expect(result[:runner_attempt_count]).to eq(1)
      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.project).to eq(project)
      expect(agent_run.issue).to eq(issue)
      expect(agent_run.status).to eq("queued")
      expect(agent_run.agent_type).to eq("claude_code")
      expect(agent_run.configuration_bundle).to be_present
    end

    # @spec CONTAINER-RUNTIME-073
    it "records selected child placement without claiming resource ownership" do
      create(:docker_host, account: project.account, identifier: "remote")
      result = activity.execute(project_id: project.id, issue_id: issue.id,
        workflow_id: "selected-host-child", runner_id: codex_runner.id, container_host: "remote", plan_docs: [ { name: "plan.md" } ])
      run = AgentRun.find(result.fetch(:agent_run_id))

      expect(run.container_host).to be_nil
      expect(run.external_metadata).to include(
        "planned_container_host" => "remote", "plan_docs" => [ { "name" => "plan.md" } ]
      )
    end

    # @spec CONTAINER-RUNTIME-073
    it "preserves actual resource ownership and planned metadata when creation is retried" do
      create(:docker_host, account: project.account, identifier: "remote")
      input = { project_id: project.id, issue_id: issue.id,
        workflow_id: "selected-host-retry", runner_id: codex_runner.id, container_host: "remote" }
      first = activity.execute(input)
      run = AgentRun.find(first.fetch(:agent_run_id))
      run.update!(container_id: "owned-container", container_host: "remote",
        external_metadata: run.external_metadata.merge("trace" => "retained"))

      second = activity.execute(input.merge(container_host: "other"))

      expect(second.fetch(:agent_run_id)).to eq(run.id)
      expect(run.reload).to have_attributes(container_id: "owned-container", container_host: "remote")
      expect(run.external_metadata).to include("planned_container_host" => "remote", "trace" => "retained")
    end

    # @spec CONTAINER-RUNTIME-073
    it "rejects an inherited remote host incompatible with the actual child runner before recording a run" do
      create(:docker_host, account: project.account, identifier: "remote")
      claude_runner.update!(auth_type: "subscription")
      before_ids = project.agent_runs.pluck(:id)

      expect {
        activity.execute(project_id: project.id, issue_id: issue.id, runner_id: claude_runner.id,
          workflow_id: "incompatible-host-child", container_host: "remote")
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("InvalidDockerHostSelection")
        expect(error.non_retryable).to be(true)
      }

      expect(project.agent_runs.pluck(:id)).to eq(before_ids)
      expect(issue.reload.paid_state).to eq("new")
    end

    it "reuses the AgentRun when retried with the same workflow_id" do
      base_input = { project_id: project.id, issue_id: issue.id, workflow_id: "wf-idempotent-123" }

      first = activity.execute(**base_input)
      second = activity.execute(**base_input)

      expect(second[:agent_run_id]).to eq(first[:agent_run_id])
      expect(AgentRun.where(temporal_workflow_id: "wf-idempotent-123").count).to eq(1)
    end

    it "returns the project max_execution_seconds in the result" do
      project.update!(max_execution_seconds: 900)
      result = activity.execute(project_id: project.id, issue_id: issue.id)

      expect(result[:max_execution_seconds]).to eq(900)
    end

    it "returns default max_execution_seconds when not customized" do
      result = activity.execute(project_id: project.id, issue_id: issue.id)

      expect(result[:max_execution_seconds]).to eq(7200)
    end

    it "returns the user override for max_execution_seconds when set" do
      project.update!(max_execution_seconds: 900)
      project.created_by.settings.update!(max_execution_seconds: 1800)

      result = activity.execute(project_id: project.id, issue_id: issue.id)

      expect(result[:max_execution_seconds]).to eq(1800)
    end

    it "accepts a custom agent_type" do
      result = activity.execute(project_id: project.id, issue_id: issue.id, agent_type: "gemini")

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.agent_type).to eq("gemini")
      expect(result[:runner_attempt_count]).to eq(1)
    end

    it "accepts copilot as a container-executable agent_type" do
      result = activity.execute(project_id: project.id, issue_id: issue.id, agent_type: "copilot")

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.agent_type).to eq("copilot")
      expect(result[:runner_attempt_count]).to eq(1)
    end

    it "derives agent_type from runner_id when only a runner is supplied" do
      runner = create(:runner, user: project.created_by, runner_key: "cursor")

      result = activity.execute(project_id: project.id, issue_id: issue.id, runner_id: runner.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.runner).to eq(runner)
      expect(agent_run.agent_type).to eq("cursor")
    end

    it "records the runner selection decision with requested and ranked alternatives" do
      runner = create(:runner, user: project.created_by, runner_key: "cursor")

      result = activity.execute(project_id: project.id, issue_id: issue.id, runner_id: runner.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      decision = agent_run.orchestration_decisions.where(decision_type: "select_agent").find_by(actor: "requested_provider")

      expect_requested_provider_decision(
        decision: decision,
        runner_id: runner.id,
        runner_key: "cursor",
        agent_type: "cursor"
      )
    end

    it "falls back to the runnable default when a requested runner_id is not container executable" do
      runner = create(:runner, user: project.created_by, runner_key: "copilot")
      allow(RunnerSupport).to receive(:container_executable_runner_key?).and_call_original
      allow(RunnerSupport).to receive(:container_executable_runner_key?).with("copilot").and_return(false)

      result = activity.execute(project_id: project.id, issue_id: issue.id, runner_id: runner.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.runner).to eq(project.created_by.runners.find_by!(runner_key: "claude"))
      expect(agent_run.agent_type).to eq("claude_code")
    end

    it "persists the goal when provided" do
      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        goal: "review",
        source_pull_request_number: 42
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.goal).to eq("review")
    end

    it "persists named plan docs for lid_planning runs" do
      result = activity.execute(
        project_id: project.id,
        goal: "lid_planning",
        plan_docs: [ { name: "docs/rdrs/RDR-051-lid-aware-agent-runs.md" } ]
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.custom_prompt).to include("docs/rdrs/RDR-051-lid-aware-agent-runs.md")
      expect(agent_run.external_metadata["plan_docs"]).to eq(
        [ { "name" => "docs/rdrs/RDR-051-lid-aware-agent-runs.md" } ]
      )
    end

    it "filters out malformed plan docs without crashing" do
      result = activity.execute(
        project_id: project.id,
        goal: "lid_planning",
        plan_docs: [ { "name" => "docs/rdrs/RDR-051.md" }, { "path" => "no-name" } ]
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.external_metadata["plan_docs"]).to eq(
        [ { "name" => "docs/rdrs/RDR-051.md" } ]
      )
    end

    %w[test_writing test_fixing refactor].each do |phase|
      it "preserves the #{phase} phase and runner when resuming a queued run" do # @spec TEMPORAL-ORCHESTRATION-019
        project.update!(tdd_mode: "non_strict")
        queued_run = create(:agent_run, :queued, :automatic,
          project: project, issue: issue, tdd_phase: phase)

        result = activity.execute(agent_run_id: queued_run.id)

        expect(result).to include(
          agent_run_id: queued_run.id,
          tdd_phase: phase,
          runner_id: queued_run.reload.runner_id,
          paused: false
        )
      end
    end

    it "does not introduce a new audit deadline for fresh startup" do # @spec TEMPORAL-ORCHESTRATION-019
      result = activity.execute(project_id: project.id, goal: "layered_verification_audit")

      expect(result).not_to have_key(:audit_timeout_seconds)
    end

    it "preserves the configured audit deadline on queued startup" do # @spec TEMPORAL-ORCHESTRATION-019
      queued_run = create(:agent_run, :queued, :automatic,
        project: project, goal: "layered_verification_audit",
        external_metadata: { "layered_verification" => { "budget" => { "max_minutes" => 3 } } })

      result = activity.execute(agent_run_id: queued_run.id)

      expect(result[:audit_timeout_seconds]).to eq(180)
    end

    it "builds the lid_planning prompt on resume when plan_docs are in external_metadata" do
      queued_run = create(:agent_run, :queued, :automatic,
        project: project,
        goal: "lid_planning",
        custom_prompt: nil,
        external_metadata: { "plan_docs" => [ { "name" => "docs/hld.md" } ] })

      activity.execute(agent_run_id: queued_run.id)

      queued_run.reload
      expect(queued_run.custom_prompt).to include("docs/hld.md")
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    it "records secret-free progress for each queued-resume setup stage" do
      queued_run = create(:agent_run, :queued, :automatic, project: project, issue: issue)

      activity.execute(agent_run_id: queued_run.id)

      diagnostics = queued_run.reload.agent_run_logs.where("metadata ->> 'type' = ?", "queued_run_resume_stage")
      stages = diagnostics.map { |log| log.metadata.fetch("stage") }

      expect(stages).to include(
        "runner_revalidation",
        "issue_state_publication",
        "user_settings",
        "marketplace_attachment",
        "policy_evaluation",
        "configuration_bundle_assignment",
        "strategy_selection"
      )
      expect(diagnostics).to all(satisfy { |log|
        log.metadata.slice("attempt", "account_id", "project_id", "stage", "outcome").values.none?(&:blank?)
      })
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    it "returns a paused result and stops setup when policy controls pause the queued run" do
      queued_run = create(:agent_run, :queued, :automatic, project: project, issue: issue)
      create_execution_policy(
        "approval_rules" => [
          {
            "conditions" => {},
            "workflow" => { "required" => true, "reason" => "Owner approval required" }
          }
        ]
      )

      result = activity.execute(agent_run_id: queued_run.id)

      expect(result).to include(agent_run_id: queued_run.id, paused: true)
      expect(queued_run.reload).to have_attributes(
        status: "paused",
        error_message: "Policy approval required: Owner approval required",
        configuration_bundle: nil
      )
      stages = queued_run.agent_run_logs.where("metadata ->> 'type' = ?", "queued_run_resume_stage")
        .pluck(Arel.sql("metadata ->> 'stage'"))
      expect(stages).to include("policy_evaluation")
      expect(stages).not_to include("configuration_bundle_assignment", "strategy_selection")
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    it "records only the failure class when a queued-resume dependency is unavailable" do
      queued_run = create(:agent_run, :queued, :automatic, project: project, issue: issue)
      allow(activity).to receive(:attach_marketplace_entries_for_resume).and_raise(
        Timeout::Error, "credential=secret-value"
      )

      expect {
        activity.execute(agent_run_id: queued_run.id)
      }.to raise_error(Timeout::Error)

      failure = queued_run.reload.agent_run_logs.where("metadata ->> 'type' = ?", "queued_run_resume_stage").find { |log|
        log.metadata["stage"] == "marketplace_attachment" && log.metadata["outcome"] == "failed"
      }
      expect(failure.metadata).to include("error_class" => "Timeout::Error")
      expect(failure.metadata.to_json).not_to include("secret-value")
      expect(failure.content).not_to include("secret-value")
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    it "resumes the original queued run after a partial setup failure" do
      queued_run = create(:agent_run, :queued, :automatic, project: project, issue: issue, tdd_phase: "refactor")
      marketplace_calls = 0
      allow(activity).to receive(:attach_marketplace_entries_for_resume).and_wrap_original do |original, **arguments|
        marketplace_calls += 1
        raise Timeout::Error, "dependency unavailable" if marketplace_calls == 1

        original.call(**arguments)
      end

      expect {
        activity.execute(agent_run_id: queued_run.id)
      }.to raise_error(Timeout::Error)

      result = activity.execute(agent_run_id: queued_run.id)

      expect(result).to include(agent_run_id: queued_run.id, tdd_phase: "refactor", runner_id: queued_run.reload.runner_id)
      expect(queued_run.reload).to have_attributes(status: "queued", temporal_workflow_id: queued_run.temporal_workflow_id)
      expect(queued_run.configuration_bundle).to be_present
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    it "resumes a queued run after scheduler admission marks it running" do
      queued_run = create(:agent_run, :queued, :automatic, project: project, issue: issue)
      queued_run.update!(status: "running", temporal_workflow_id: "queued-#{project.id}-#{queued_run.id}")

      result = activity.execute(agent_run_id: queued_run.id)

      expect(result[:agent_run_id]).to eq(queued_run.id)
      expect(queued_run.reload).to have_attributes(
        status: "running",
        temporal_workflow_id: "queued-#{project.id}-#{queued_run.id}"
      )
      expect(queued_run.configuration_bundle).to be_present
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    it "rejects a late queued-resume attempt without changing a terminal run" do
      queued_run = create(:agent_run, :queued, :automatic, project: project, issue: issue)
      queued_run.update!(status: "failed", error_message: "newer terminal failure")

      expect {
        activity.execute(agent_run_id: queued_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("QueuedRunResumeSuperseded")
        expect(error.non_retryable).to be(true)
      }

      expect(queued_run.reload).to have_attributes(status: "failed", error_message: "newer terminal failure")
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    it "rejects a terminal update after strategy selection before admitting execution" do
      queued_run = create(:agent_run, :queued, :automatic, project: project, issue: issue)
      allow(activity).to receive(:record_queued_resume_stage).and_wrap_original do |original, agent_run, attempt, stage, outcome, **arguments|
        original.call(agent_run, attempt, stage, outcome, **arguments)
        agent_run.update!(status: "failed", error_message: "newer terminal failure") if stage == "strategy_selection" && outcome == "completed"
      end

      expect {
        activity.execute(agent_run_id: queued_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("QueuedRunResumeSuperseded")
        expect(error.non_retryable).to be(true)
      }

      expect(queued_run.reload).to have_attributes(status: "failed", error_message: "newer terminal failure")
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    it "records cancellation without terminalizing the queued run" do
      queued_run = create(:agent_run, :queued, :automatic, project: project, issue: issue)
      allow(activity).to receive(:validate_and_sync_resumed_runner!).and_raise(
        Temporalio::Error::CanceledError, "activity cancelled"
      )

      expect {
        activity.execute(agent_run_id: queued_run.id)
      }.to raise_error(Temporalio::Error::CanceledError)

      cancellation = queued_run.reload.agent_run_logs.where("metadata ->> 'type' = ?", "queued_run_resume_stage").find { |log|
        log.metadata["stage"] == "runner_revalidation" && log.metadata["outcome"] == "cancelled"
      }
      expect(cancellation.metadata).not_to have_key("error_class")
      expect(queued_run.status).to eq("queued")
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    it "rejects a superseded retry without touching another tenant's queued run" do
      queued_run = create(:agent_run, :queued, :automatic, project: project, issue: issue,
        external_metadata: { "queued_run_resume" => { "attempt" => 2 } })
      other_project = create(:project, primary_language: "Ruby")
      other_run = create(:agent_run, :queued, :automatic, project: other_project)

      expect {
        activity.execute(agent_run_id: queued_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("QueuedRunResumeSuperseded")
      }

      expect(other_run.reload).to have_attributes(status: "queued", external_metadata: {})
      expect(other_run.agent_run_logs).to be_empty
    end

    # @spec LID-RUNS-005
    it "includes the stored plan source alongside metadata docs when resuming planning" do
      queued_run = create(:agent_run, :queued, :automatic,
        project: project, goal: "lid_planning", custom_prompt: nil,
        plan_doc_source: "docs/rdrs/RDR-001-seasonal-data-core.md",
        external_metadata: { "plan_docs" => [ { "name" => "docs/hld.md" } ] })

      activity.execute(agent_run_id: queued_run.id)

      prompt = queued_run.reload.custom_prompt
      expect(prompt).to include("docs/rdrs/RDR-001-seasonal-data-core.md", "docs/hld.md")
      expect(prompt).to include("no `[inferred]` marker")
      expect(prompt).not_to include("No named plan docs were provided")
    end

    it "persists the focus when provided" do
      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        focus: "ci_fix"
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.focus).to eq("ci_fix")
      expect(result[:focus]).to eq("ci_fix")
    end

    describe "enqueue-time tier capability validation" do # @spec RUNNER-FALLBACK-010
      before do
        allow(Runners::DefaultTierModelIds).to receive(:call).and_return({})
      end

      it "fails the run fast when no runner in the dispatch order supports the selected tier" do
        queued_run = create(:agent_run, :queued, project: project, issue: issue,
          runner: claude_runner, agent_type: "claude_code")
        llm_model = create(:llm_model, provider: "anthropic", model_id: "claude-opus-4-1", tier: "high")
        stub_model_selection(llm_model: llm_model)
        claude_runner.update!(tier_models: { "low" => { "model_id" => "claude-haiku", "provider_id" => claude_runner.id } })

        expect {
          activity.execute(agent_run_id: queued_run.id)
        }.to raise_error(Temporalio::Error::ApplicationError) { |error|
          expect(error.type).to eq("NoTierCapableRunner")
          expect(error.non_retryable).to be(true)
          expect(error.message).to start_with("No runner supports tier high")
        }

        queued_run.reload
        expect(queued_run.status).to eq("failed")
        expect(queued_run.error_message).to start_with("No runner supports tier high")
      end

      it "does not fail the run when a dispatch candidate supports the selected tier" do
        queued_run = create(:agent_run, :queued, project: project, issue: issue,
          runner: claude_runner, agent_type: "claude_code")
        llm_model = create(:llm_model, provider: "anthropic", model_id: "claude-opus-4-1", tier: "high")
        stub_model_selection(llm_model: llm_model)
        claude_runner.update!(tier_models: { "high" => { "model_id" => "claude-opus-4-1", "provider_id" => claude_runner.id } })

        result = activity.execute(agent_run_id: queued_run.id)

        expect(result[:agent_run_id]).to eq(queued_run.id)
        expect(queued_run.reload.status).to eq("queued")
      end

      # @spec RUNNER-FALLBACK-024 — an explicit per-run model request routes by
      # the exact pinned model, so this generic tier gate must not fail it at
      # enqueue time even when no runner has the model's tier configured;
      # dispatch revalidates the exact pin per candidate instead.
      it "skips the check for an explicit per-run model request lacking the model's tier config" do
        requested = create(:llm_model, provider: "anthropic", model_id: "claude-opus-4-1", tier: "high")
        queued_run = create(:agent_run, :queued, project: project, issue: issue,
          runner: claude_runner, agent_type: "claude_code",
          requested_model: requested.model_id, requested_model_source: "explicit")
        stub_model_selection(llm_model: requested)
        claude_runner.update!(tier_models: { "low" => { "model_id" => "claude-haiku", "provider_id" => claude_runner.id } })

        result = activity.execute(agent_run_id: queued_run.id)

        expect(result[:agent_run_id]).to eq(queued_run.id)
        expect(queued_run.reload.status).to eq("queued")
      end

      it "skips the check for analyze_issue runs, which never dispatch through the tier filter" do
        queued_run = create(:agent_run, :queued, project: project, issue: issue,
          runner: claude_runner, agent_type: "claude_code", goal: "analyze_issue")
        llm_model = create(:llm_model, provider: "anthropic", model_id: "claude-opus-4-1", tier: "high")
        stub_model_selection(llm_model: llm_model)
        claude_runner.update!(tier_models: { "low" => { "model_id" => "claude-haiku", "provider_id" => claude_runner.id } })

        expect {
          activity.execute(agent_run_id: queued_run.id)
        }.not_to raise_error
      end

      it "skips the check when no dispatch candidate can be resolved" do
        queued_run = create(:agent_run, :queued, project: project, issue: issue,
          runner: claude_runner, agent_type: "claude_code")
        llm_model = create(:llm_model, provider: "anthropic", model_id: "claude-opus-4-1", tier: "high")
        stub_model_selection(llm_model: llm_model)
        claude_runner.update!(tier_models: { "low" => { "model_id" => "claude-haiku", "provider_id" => claude_runner.id } })
        allow(Runners::TierCapability).to receive(:dispatch_candidates).and_return([])

        expect {
          activity.execute(agent_run_id: queued_run.id)
        }.not_to raise_error
      end

      it "fails the run fast at create time, before a dispatch cycle is burned" do
        llm_model = create(:llm_model, provider: "anthropic", model_id: "claude-opus-4-1", tier: "high")
        stub_model_selection(llm_model: llm_model)
        claude_runner.update!(tier_models: { "low" => { "model_id" => "claude-haiku", "provider_id" => claude_runner.id } })

        expect {
          activity.execute(project_id: project.id, issue_id: issue.id)
        }.to raise_error(Temporalio::Error::ApplicationError) { |error|
          expect(error.type).to eq("NoTierCapableRunner")
          expect(error.non_retryable).to be(true)
        }

        agent_run = AgentRun.find_by!(project: project, issue: issue)
        expect(agent_run.status).to eq("failed")
        expect(agent_run.error_message).to start_with("No runner supports tier high")
        expect(agent_run.iterations).to eq(0)
      end

      it "skips the check for paused runs" do
        paused_run = create(:agent_run, project: project, issue: issue, status: "paused",
          paused_at: Time.current, runner: claude_runner, agent_type: "claude_code")
        llm_model = create(:llm_model, provider: "anthropic", model_id: "claude-opus-4-1", tier: "high")
        stub_model_selection(llm_model: llm_model)
        claude_runner.update!(tier_models: { "low" => { "model_id" => "claude-haiku", "provider_id" => claude_runner.id } })

        result = activity.execute(agent_run_id: paused_run.id)

        expect(result[:agent_run_id]).to eq(paused_run.id)
        expect(paused_run.reload.status).to eq("paused")
      end
    end

    describe "review_depth_snapshot" do # @spec REVIEW-DEPTH-006
      it "snapshots the project's review_depth preset onto a review run" do
        project.update!(review_settings: {
          "methods" => { "paid_agent" => { "review_depth" => "focused" } }
        })

        result = activity.execute(
          project_id: project.id,
          goal: "review",
          source_pull_request_number: 42
        )

        agent_run = AgentRun.find(result[:agent_run_id])
        expect(agent_run.review_depth_snapshot).to eq("focused")
      end

      it "snapshots balanced as the default preset when the project has none" do
        result = activity.execute(
          project_id: project.id,
          goal: "review",
          source_pull_request_number: 42
        )

        agent_run = AgentRun.find(result[:agent_run_id])
        expect(agent_run.review_depth_snapshot).to eq("balanced")
      end
    end

    it "uses the configured primary runner when agent type is omitted" do
      codex_runner = create(:runner, user: project.created_by, runner_key: "codex")
      project.created_by.settings.update!(default_agent_runner: codex_runner.routing_key)

      result = activity.execute(project_id: project.id, issue_id: issue.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.runner).to eq(codex_runner)
      expect(agent_run.agent_type).to eq("codex")
    end

    it "fails fast when a selected runner is disabled for agent runs" do
      codex_runner = create(:runner, user: project.created_by, runner_key: "codex")
      codex_runner.update!(enabled_for_agent_runs: false)

      expect {
        activity.execute(project_id: project.id, issue_id: issue.id, runner_id: codex_runner.id)
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("NoRunnableProvider")
        expect(error.non_retryable).to be(true)
      }
    end

    it "fails fast when an explicit runner_id no longer resolves" do
      missing_provider_id = create(:runner, user: project.created_by, runner_key: "cursor").id
      Runner.find(missing_provider_id).destroy!

      expect {
        activity.execute(
          project_id: project.id,
          issue_id: issue.id,
          runner_id: missing_provider_id,
          agent_type: "claude_code"
        )
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("NoRunnableProvider")
        expect(error.non_retryable).to be(true)
      }

      decision = project.orchestration_decisions.order(:id).last

      expect_failed_provider_decision(decision: decision, runner_id: missing_provider_id)
    end

    it "uses the goal-specific runner for fresh review runs" do
      codex_runner = create(:runner, user: project.created_by, runner_key: "codex")
      project.created_by.settings.update!(default_agent_runners_by_goal: { "review" => codex_runner.routing_key })

      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        goal: "review",
        source_pull_request_number: 42
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.runner).to eq(codex_runner)
      expect(agent_run.agent_type).to eq("codex")
    end

    it "refreshes automatic runs to the goal-specific default runner on resume" do
      codex_runner = create(:runner, user: project.created_by, runner_key: "codex")
      queued_run = create(
        :agent_run,
        :queued,
        project: project,
        issue: issue,
        source_pull_request_number: 42,
        trigger_type: "automatic",
        goal: "review"
      )
      project.created_by.settings.update!(default_agent_runners_by_goal: { "review" => codex_runner.routing_key })

      result = activity.execute(agent_run_id: queued_run.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.runner).to eq(codex_runner)
      expect(agent_run.agent_type).to eq("codex")
      expect(agent_run.status).to eq("queued")
      expect(agent_run.configuration_bundle.definition).to include(
        "runner_id" => codex_runner.id,
        "agent_type" => "codex"
      )
    end

    # @spec CONTAINER-RUNTIME-089
    it "preserves the admitted runner when an automatic run is selected-only" do
      codex_runner = create(:runner, user: project.created_by, runner_key: "codex")
      queued_run = create(:agent_run, :queued, project: project, issue: issue,
        runner: claude_runner, agent_type: "claude_code", trigger_type: "automatic",
        goal: "review", source_pull_request_number: 42,
        external_metadata: { "runner_selection_mode" => "selected_only" })
      project.created_by.settings.update!(default_agent_runners_by_goal: { "review" => codex_runner.routing_key })

      result = activity.execute(agent_run_id: queued_run.id)

      expect(queued_run.reload.runner_id).to eq(claude_runner.id)
      expect(result[:agent_run_id]).to eq(queued_run.id)
      expect(queued_run.agent_type).to eq("claude_code")
      expect(queued_run).to be_selected_runner_only
    end

    # @spec TEMPORAL-ORCHESTRATION-009
    it "rejects a resumed create_pr run for an issue awaiting clarification without changing its state" do
      queued_run = create(:agent_run, :queued, project: project, issue: issue, goal: "create_pr")
      issue.update!(
        paid_state: "needs_input",
        labels: [ project.enhance_issue_needs_input_label_name ],
        needs_input_questions: [ "Which users should receive the first rollout?" ]
      )

      expect {
        activity.execute(agent_run_id: queued_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("IssueAwaitingInput")
        expect(error.non_retryable).to be(true)
      }

      expect(issue.reload).to have_attributes(
        paid_state: "needs_input",
        labels: [ project.enhance_issue_needs_input_label_name ],
        needs_input_questions: [ "Which users should receive the first rollout?" ]
      )
    end

    # @spec TEMPORAL-ORCHESTRATION-009
    it "resumes an unrelated run without changing an issue awaiting clarification" do
      queued_run = create(
        :agent_run,
        :queued,
        project: project,
        issue: issue,
        goal: "review",
        source_pull_request_number: 42
      )
      issue.update!(
        paid_state: "needs_input",
        labels: [ project.enhance_issue_needs_input_label_name ],
        needs_input_questions: [ "Which users should receive the first rollout?" ]
      )

      result = activity.execute(agent_run_id: queued_run.id)

      expect(result[:agent_run_id]).to eq(queued_run.id)
      expect(issue.reload).to have_attributes(
        paid_state: "needs_input",
        labels: [ project.enhance_issue_needs_input_label_name ],
        needs_input_questions: [ "Which users should receive the first rollout?" ]
      )
    end

    # @spec TEMPORAL-ORCHESTRATION-009
    # Mirror of the queued path: the resume path trips the same
    # `clarification_pending?` check, so a stale `needs_input_questions` with
    # a recent analyzer-confirmed verdict must not block the queued run
    # (#4196).
    it "resumes a queued create_pr run when the analyzer verdict confirmed sufficient context even though needs_input_questions is stored" do
      queued_run = create(:agent_run, :queued, project: project, issue: issue, goal: "create_pr")
      issue.update!(
        needs_input_questions: [ "Which users should receive the first rollout?" ],
        last_analyzer_sufficient_context: true,
        last_analyzed_at: 1.minute.ago
      )

      expect {
        activity.execute(agent_run_id: queued_run.id)
      }.not_to raise_error
    end

    it "preserves the existing configuration bundle on resume when provider selection is unchanged" do
      existing_bundle = create_runtime_bundle(existing_create_pr_bundle_definition)
      queued_run = create(:agent_run,
        :queued,
        project: project,
        issue: issue,
        runner: claude_runner,
        agent_type: "claude_code",
        configuration_bundle: existing_bundle)

      activity.execute(agent_run_id: queued_run.id)

      expect(queued_run.reload.configuration_bundle).to eq(existing_bundle)
    end

    it "records schedule_to_start latency per account when resuming a queued run" do
      queued_run = create(
        :agent_run,
        :queued,
        project: project,
        issue: issue,
        created_at: 2.hours.ago,
        queue_entered_at: 90.seconds.ago
      )

      freeze_time do
        activity.execute(agent_run_id: queued_run.id)
      end

      metric_log = queued_run.reload.agent_run_logs.metric.order(:id).last
      expect_schedule_to_start_metric(metric_log, account_id: project.account_id, project_id: project.id, min_seconds: 89.0)
    end

    it "recomputes the configuration bundle on resume when automatic runner selection changes" do
      existing_bundle = create(:configuration_bundle,
        account: project.account,
        definition: existing_review_bundle_definition)
      queued_run = create_review_run_with_bundle(existing_bundle)
      project.created_by.settings.update!(default_agent_runners_by_goal: { "review" => codex_runner.routing_key })

      activity.execute(agent_run_id: queued_run.id)

      queued_run.reload
      expect(queued_run.runner).to eq(codex_runner)
      expect(queued_run.agent_type).to eq("codex")
      expect(queued_run.configuration_bundle).not_to eq(existing_bundle)
      expect(queued_run.configuration_bundle.definition).to include(
        "runner_id" => codex_runner.id,
        "agent_type" => "codex"
      )
    end

    it "recomputes the configuration bundle on resume when model selection metadata becomes available" do
      existing_bundle = create(:configuration_bundle,
        account: project.account,
        definition: existing_create_pr_bundle_definition)
      queued_run = create(:agent_run,
        :queued,
        project: project,
        issue: issue,
        runner: claude_runner,
        agent_type: "claude_code",
        configuration_bundle: existing_bundle)
      llm_model = create(:llm_model, provider: "openai", model_id: "gpt-5.4")
      # The pinned selection tier must be satisfiable so the enqueue-time
      # tier capability check does not fail the run before the bundle is
      # recomputed.
      claude_runner.update!(tier_models: { "high" => { "model_id" => "claude-opus-4-1", "provider_id" => claude_runner.id } })

      stub_model_selection(llm_model: llm_model)

      activity.execute(agent_run_id: queued_run.id)

      queued_run.reload
      expect(queued_run.configuration_bundle).not_to eq(existing_bundle)
      expect_model_selection_bundle(queued_run.configuration_bundle)
    end

    def existing_review_bundle_definition
      {
        "schema_version" => 2,
        "goal" => "review",
        "agent_type" => "claude_code",
        "runner_id" => claude_runner.id,
        "ordered_runner_set" => [ claude_runner.runner_key ]
      }
    end

    def existing_create_pr_bundle_definition
      {
        "schema_version" => 2,
        "goal" => "create_pr",
        "agent_type" => "claude_code",
        "runner_id" => claude_runner.id,
        "ordered_runner_set" => [ claude_runner.runner_key ],
        "marketplace_entries" => [],
        "experiments" => {}
      }
    end

    def create_review_run_with_bundle(bundle)
      create(:agent_run,
        :queued,
        :automatic,
        project: project,
        issue: issue,
        source_pull_request_number: 42,
        goal: "review",
        runner: claude_runner,
        agent_type: "claude_code",
        configuration_bundle: bundle)
    end

    def create_runtime_bundle(definition)
      assigner = ConfigurationBundles::AssignToRun.new(agent_run: build(:agent_run, project: project, issue: issue))
      fingerprint = assigner.send(:bundle_fingerprint, definition)

      create(:configuration_bundle,
        account: project.account,
        definition: definition,
        fingerprint: fingerprint,
        context: {
          "identity" => {
            "fingerprint" => fingerprint,
            "fingerprint_algorithm" => "sha256",
            "schema_version" => 2
          }
        },
        name: "Runtime Bundle #{fingerprint.first(12)}",
        status: "active",
        strategy: "runtime_snapshot")
    end

    def stub_model_selection(llm_model:)
      allow(Models::Select).to receive(:call) do |agent_run:|
        create(:model_selection,
          agent_run: agent_run,
          llm_model: llm_model,
          selector_type: "override",
          tier: "high")
      end
    end

    def expect_model_selection_bundle(bundle)
      expect(bundle.definition).to include(
        "model_selection" => hash_including(
          "selector_type" => "override",
          "tier" => "high"
        )
      )
    end

    def expect_schedule_to_start_metric(metric_log, account_id:, project_id:, min_seconds:)
      expect(metric_log.metadata).to include(
        "type" => "schedule_to_start_latency",
        "account_id" => account_id
      )

      payload = JSON.parse(metric_log.content)
      expect(payload).to include(
        "metric_name" => "schedule_to_start_latency",
        "account_id" => account_id,
        "project_id" => project_id,
        "queue" => Paid.agent_task_queue
      )
      expect(payload.fetch("seconds")).to be >= min_seconds
    end

    it "fails fast when a resumed queued run refreshes to a runner now disabled for agent runs" do
      codex_runner = create(:runner, user: project.created_by, runner_key: "codex")
      queued_run = create(:agent_run, :queued, :automatic,
        project: project, issue: issue, runner: claude_runner, agent_type: "claude_code")
      codex_runner.update!(enabled_for_agent_runs: false)
      allow(activity).to receive(:resolve_runner_selection).and_return([ codex_runner.id, "codex" ])

      expect {
        activity.execute(agent_run_id: queued_run.id)
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("NoRunnableProvider")
        expect(error.non_retryable).to be(true)
      }

      expect(queued_run.reload.runner).to eq(claude_runner)
      expect(queued_run.agent_type).to eq("claude_code")
      expect(queued_run.status).to eq("queued")
    end

    it "persists draft review round tracking metadata when provided" do
      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        count_toward_draft_review_round: true,
        expected_draft_review_count: 3
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.count_toward_draft_review_round).to be(true)
      expect(agent_run.expected_draft_review_count).to eq(3)
    end

    it "requires expected_draft_review_count when tracking draft review rounds" do
      expect {
        activity.execute(
          project_id: project.id,
          issue_id: issue.id,
          count_toward_draft_review_round: true
        )
      }.to raise_error(ActiveRecord::RecordInvalid, /Expected draft review count is required/)
    end

    it "defaults goal to create_pr when not provided" do
      result = activity.execute(project_id: project.id, issue_id: issue.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.goal).to eq("create_pr")
    end

    it "returns deduplicated runner_attempt_count when fallback is enabled" do
      allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude cursor codex])
      project.created_by.runners.find_or_create_by!(runner_key: "cursor")
      project.created_by.runners.find_or_create_by!(runner_key: "codex")
      project.created_by.settings.update!(fallback_enabled: true, fallback_runners: %w[claude cursor codex])

      result = activity.execute(project_id: project.id, issue_id: issue.id, agent_type: "claude_code")

      expect(result[:runner_attempt_count]).to eq(3)
    end

    # @spec RUNNER-USAGE-002
    it "does not count fallback-only providers disabled for agent runs" do
      allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude cursor codex])
      project.created_by.runners.find_or_create_by!(
        runner_key: "cursor",
        enabled_for_agent_runs: false,
        enabled_for_fallback: true
      )
      project.created_by.settings.update!(fallback_enabled: true, fallback_runners: [])

      result = activity.execute(project_id: project.id, issue_id: issue.id, agent_type: "claude_code")

      expect(result[:runner_attempt_count]).to eq(1)
    end

    it "returns one attempt for an explicitly selected runner when fallback is disabled" do
      runner = create(:runner, user: project.created_by, runner_key: "cursor")
      project.created_by.settings.update!(fallback_enabled: false, fallback_runners: [ runner.routing_key ])

      result = activity.execute(project_id: project.id, issue_id: issue.id, runner_id: runner.id, agent_type: "cursor")

      expect(result[:runner_attempt_count]).to eq(1)
    end

    it "counts fallbacks for an explicitly selected runner only when fallback is enabled" do
      primary_provider = create(:runner, user: project.created_by, runner_key: "cursor")
      fallback_provider = create(:runner, user: project.created_by, runner_key: "codex")
      project.created_by.runners.find_by!(runner_key: "claude").update!(enabled_for_fallback: false)
      project.created_by.settings.update!(fallback_enabled: true, fallback_runners: [ fallback_provider.routing_key ])

      result = activity.execute(project_id: project.id, issue_id: issue.id, runner_id: primary_provider.id, agent_type: "cursor")

      expect(result[:runner_attempt_count]).to eq(2)
    end

    # @spec RUNNER-USAGE-003
    it "includes rate-limit fallback entries enabled for agent runs in runner_attempt_count" do
      allow(RunnerSupport).to receive(:container_executable_runner_keys).and_return(%w[claude cursor])
      api_key = create(:provider_api_key, user: project.created_by, api_service_type: "anthropic")
      project.created_by.runners.create!(
        runner_key: "claude",
        auth_type: "api_key",
        provider_api_key: api_key,
        fallback_role: "rate_limit_fallback",
        enabled_for_agent_runs: true,
        enabled_for_fallback: true
      )
      project.created_by.runners.find_or_create_by!(runner_key: "cursor")
      project.created_by.settings.update!(fallback_enabled: true, fallback_runners: [ "cursor" ])

      result = activity.execute(project_id: project.id, issue_id: issue.id, agent_type: "claude_code")

      expect(result[:runner_attempt_count]).to eq(3)
    end

    it "warns when the selected runner is already rate limited" do
      logger = instance_spy(Logger, info: nil, warn: nil)
      allow(activity).to receive(:logger).and_return(logger)

      create(
        :provider_state,
        :rate_limited,
        user: project.created_by,
        runner_name: "claude"
      )

      activity.execute(project_id: project.id, issue_id: issue.id)

      expect(logger).to have_received(:warn).with(
        hash_including(
          message: "agent_execution.selected_runner_rate_limited",
          project_id: project.id,
          runner_key: "claude",
          runner_state_name: "claude",
          agent_type: "claude_code",
          goal: "create_pr"
        )
      )
    end

    it "updates the issue paid_state to in_progress" do
      activity.execute(project_id: project.id, issue_id: issue.id)

      expect(issue.reload.paid_state).to eq("in_progress")
    end

    it "records create_agent_run phase starting at the run creation time" do
      result = activity.execute(project_id: project.id, issue_id: issue.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      phase = AgentRunPhase.order(:id).last

      expect(phase.phase_key).to eq("create_agent_run")
      expect(phase.started_at.to_i).to eq(agent_run.created_at.to_i)
      expect(phase.started_at).to be >= agent_run.created_at
    end

    it "does not fail when phase recording raises" do
      allow(AgentRunPhase).to receive(:record!).and_raise(StandardError, "phase write failed")
      result = nil

      expect {
        result = activity.execute(project_id: project.id, issue_id: issue.id)
      }.not_to raise_error

      expect(AgentRun.find(result[:agent_run_id]).status).to eq("queued")
      expect(issue.reload.paid_state).to eq("in_progress")
    end

    it "does not fail when model selection raises" do
      allow(Models::Select).to receive(:call).and_raise(StandardError, "selection blew up")
      result = nil

      expect {
        result = activity.execute(project_id: project.id, issue_id: issue.id)
      }.not_to raise_error

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.status).to eq("queued")
      expect(agent_run.model_selection).to be_nil
      expect(issue.reload.paid_state).to eq("in_progress")
    end

    it "pauses the run when execution policy approval is required" do
      create_execution_policy(
        "controls" => { "runner_allowlist" => [ "claude" ] },
        "risk_rules" => [
          { "name" => "bugfix", "conditions" => { "issue_labels_any" => [ "bug" ] }, "score" => 80 }
        ],
        "approval_rules" => [
          {
            "name" => "owner_review",
            "conditions" => { "risk_score_gte" => 80 },
            "workflow" => { "required" => true, "reason" => "Owner approval required", "approvers" => [ "repo_owner" ] }
          }
        ]
      )
      issue.update!(labels: [ "bug" ])

      result = activity.execute(project_id: project.id, issue_id: issue.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(result[:paused]).to be(true)
      expect(agent_run.status).to eq("paused")
      expect(agent_run.error_message).to eq("Policy approval required: Owner approval required")
      expect(agent_run.guardrail_context.dig("policy_controls", "approval", "required")).to be(true)
    end

    # @spec EXECUTION-AUDIT-004
    it "records requested and queued execution audit events" do
      result = activity.execute(project_id: project.id, issue_id: issue.id)

      agent_run = AgentRun.find(result[:agent_run_id])
      events = ExecutionAuditEvent.for_agent_run(agent_run)
        .where(event_name: %w[execution.requested execution.queued])
        .order(:id)

      expect(events.pluck(:event_name)).to eq(%w[execution.requested execution.queued])
      expect(events.map(&:actor_id)).to eq([ "activities.create_agent_run", "activities.create_agent_run" ])
    end

    it "redacts the custom prompt before persistence when prompt redaction is enabled" do
      create_execution_policy(
        "controls" => {
          "prompt_redaction" => {
            "enabled" => true,
            "classify" => true,
            "block_fully_redacted" => false
          }
        }
      )
      custom_prompt = "token=" + "ghp_" + "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmn"

      result = activity.execute(
        project_id: project.id,
        issue_id: issue.id,
        custom_prompt:
      )

      agent_run = AgentRun.find(result[:agent_run_id])
      expect(agent_run.custom_prompt).to include("[REDACTED:")
      expect(agent_run.guardrail_context.dig("policy_controls", "classification")).not_to be_empty
      expect(agent_run.status).to eq("queued")
    end

    def create_execution_policy(rules)
      create(:coordination_policy,
        :active,
        account: project.account,
        project: project,
        policy_type: "execution",
        policy_key: "agent_execution").tap do |policy|
        policy.current_version.update!(rules: rules)
      end
    end

    it "records a failed phase when later side effects raise" do
      allow(Issue).to receive(:find).with(issue.id).and_return(issue)
      allow(issue).to receive(:update!).and_raise(StandardError, "issue update failed")

      expect {
        activity.execute(project_id: project.id, issue_id: issue.id)
      }.to raise_error(StandardError, "issue update failed")

      phase = AgentRunPhase.order(:id).last
      expect(phase.phase_key).to eq("create_agent_run")
      expect(phase.status).to eq("failed")
      expect(phase.metadata["error_class"]).to eq("StandardError")
    end

    it "raises ActiveRecord::RecordNotFound for invalid project_id" do
      expect {
        activity.execute(project_id: -1, issue_id: issue.id)
      }.to raise_error(ActiveRecord::RecordNotFound)
    end

    it "raises ActiveRecord::RecordNotFound for invalid issue_id" do
      expect {
        activity.execute(project_id: project.id, issue_id: -1)
      }.to raise_error(ActiveRecord::RecordNotFound)
    end

    context "with prompt versioning" do
      let(:github_client) { instance_double(GithubClient, issue_comments: []) }

      let!(:prompt) do
        p = Prompt.global.find_or_create_by!(slug: "coding.issue_implementation") do |record|
          record.name = "Issue implementation"
          record.category = "coding"
          record.active = true
        end
        p.create_version!(
          template: <<~'TEMPLATE'
            Work on {{title}} (#{{issue_number}})

            {{body}}

            Test: {{test_command}}
            Lint: {{lint_command}}
          TEMPLATE
        )
        p
      end

      before do
        project.update!(allowed_github_usernames: [ issue.github_creator_login ])
        allow(GithubClient).to receive(:new).and_return(github_client)
      end

      it "resolves prompt version without materializing a custom prompt for create_pr" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        agent_run = AgentRun.find(result[:agent_run_id])
        expect(agent_run.prompt_version).to eq(prompt.current_version)
        expect(agent_run.custom_prompt).to be_nil
      end

      # @spec POLYGLOT-TEST-011
      # @spec POLYGLOT-TEST-014
      it "keeps database-dependent tests when the run plans no external database service" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        agent_run = AgentRun.find(result[:agent_run_id])
        prompt_text = agent_run.prompt_for_issue
        expect(prompt_text).to include(issue.title)
        expect(prompt_text).to include(issue.github_number.to_s)
        expect(prompt_text).to include("Test: bundle exec rspec")
        expect(prompt_text).to include("Lint: bundle exec rubocop")
        expect(prompt_text).not_to include("No test command configured")
      end

      # @spec POLYGLOT-TEST-014
      it "omits database-dependent tests when a planned database service was not provisioned" do
        database_container = create(:service_container, :running, account: project.account, image: "postgres:16")
        create(:project_service_container, project: project, service_container: database_container)

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        agent_run = AgentRun.find(result[:agent_run_id])
        prompt_text = agent_run.prompt_for_issue
        expect(prompt_text).to include('Test: echo "No test command configured"')
        expect(prompt_text).to include("Environment Constraints")
        expect(prompt_text).not_to include("DATABASE_URL")
      end

      # @spec POLYGLOT-TEST-003
      it "renders every language's command for a polyglot project at runtime" do
        project.update!(repo_profile: { "test_languages" => [ "ruby", "elixir" ] })
        database_container = create(:service_container, :running, account: project.account, image: "postgres:16")
        create(:project_service_container, project: project, service_container: database_container)

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        agent_run = AgentRun.find(result[:agent_run_id])
        provision_database_service(agent_run, database_container)
        prompt_text = agent_run.prompt_for_issue
        expect(prompt_text).to include("Test: bundle exec rspec, then mix test")
        expect(prompt_text).to include("Lint: bundle exec rubocop, then mix credo --strict")
      end

      it "does not assign prompt_version when custom_prompt is provided" do
        result = activity.execute(
          project_id: project.id,
          issue_id: issue.id,
          custom_prompt: "Do something custom"
        )

        agent_run = AgentRun.find(result[:agent_run_id])
        expect(agent_run.prompt_version).to be_nil
        expect(agent_run.custom_prompt).to eq("Do something custom")
      end

      it "does not assign prompt_version when no issue is present" do
        result = activity.execute(
          project_id: project.id,
          issue_id: nil,
          custom_prompt: "No issue prompt"
        )

        agent_run = AgentRun.find(result[:agent_run_id])
        expect(agent_run.prompt_version).to be_nil
        expect(agent_run.custom_prompt).to eq("No issue prompt")
      end

      it "handles nil when Prompts::Resolve returns nil" do
        prompt.update!(active: false)

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        agent_run = AgentRun.find(result[:agent_run_id])
        expect(agent_run.prompt_version).to be_nil
        expect(agent_run.custom_prompt).to be_nil
      end

      it "does not use prompt version when issue is untrusted" do
        untrusted_issue = create(:issue, project: project, github_creator_login: "untrusted-user")

        result = activity.execute(project_id: project.id, issue_id: untrusted_issue.id)

        agent_run = AgentRun.find(result[:agent_run_id])
        expect(agent_run.prompt_version).to be_nil
        expect(agent_run.custom_prompt).to be_nil
      end

      it "rejects analyze_issue for an untrusted issue" do
        untrusted_issue = create(:issue, project: project, github_creator_login: "untrusted-user")

        expect {
          activity.execute(project_id: project.id, issue_id: untrusted_issue.id, goal: "analyze_issue")
        }.to raise_error(Temporalio::Error::ApplicationError) { |error|
          expect(error.type).to eq("UntrustedIssue")
          expect(error.non_retryable).to be(true)
        }
      end

      it "rejects enhance_issue for an untrusted issue" do
        untrusted_issue = create(:issue, project: project, github_creator_login: "untrusted-user")

        expect {
          activity.execute(project_id: project.id, issue_id: untrusted_issue.id, goal: "enhance_issue")
        }.to raise_error(Temporalio::Error::ApplicationError) { |error|
          expect(error.type).to eq("UntrustedIssue")
          expect(error.non_retryable).to be(true)
        }
      end

      it "includes trusted issue comments in the assembled runtime prompt" do
        trusted_login = "trusted-dev"
        project.update!(allowed_github_usernames: [ issue.github_creator_login, trusted_login ])
        comment = OpenStruct.new(
          user: OpenStruct.new(login: trusted_login),
          body: "Please also update the docs"
        )
        allow(Prompts::BuildForIssue).to receive(:conversation_section_for).and_call_original
        allow(github_client).to receive(:issue_comments).and_return([ comment ])

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        agent_run = AgentRun.find(result[:agent_run_id])
        prompt_text = agent_run.prompt_for_issue
        expect(agent_run.custom_prompt).to be_nil
        expect(prompt_text).to include("Conversation Comments")
        expect(prompt_text).to include("Please also update the docs")
      end

      it "injects style guides and records exposures for the assembled runtime prompt" do
        guide = create(:style_guide, account: project.account, project: nil, name: "Team Guide", raw_content: "Prefer small methods.")

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        agent_run = AgentRun.find(result[:agent_run_id])
        prompt_text = agent_run.effective_prompt
        exposure = agent_run.style_guide_run_exposures.find_by!(style_guide: guide)
        expect(prompt_text).to include("Team Guide")
        expect(exposure.style_guide_version).to eq(guide.current_version)
      end

      it "assembles service environment guidance for provisioned database services" do
        database_container = create(:service_container, :running, account: project.account)
        project.service_containers << database_container

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        agent_run = AgentRun.find(result[:agent_run_id])
        provision_database_service(agent_run, database_container)
        prompt_text = agent_run.prompt_for_issue
        expect(prompt_text).to include("Available Services")
        expect(prompt_text).to include("Database Schema Workflow")
        expect(prompt_text).to include("DATABASE_URL")
        expect(prompt_text).not_to include("Environment Constraints")
      end

      it "records no versioned service environment prompt blocks before provisioning" do
        project.service_containers << create(:service_container, :running, account: project.account)

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        agent_run = AgentRun.find(result[:agent_run_id])
        phase = agent_run.agent_run_phases.find_by!(phase_key: "create_agent_run")

        expect(phase.metadata["service_environment_prompt_blocks"]).to eq([])
      end

      it "separates assembled sections from a template without a trailing newline" do
        prompt.current_version.update_column(:template, "Work on {{title}}")
        database_container = create(:service_container, :running, account: project.account)
        project.service_containers << database_container

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        agent_run = AgentRun.find(result[:agent_run_id])
        provision_database_service(agent_run, database_container)
        expect(agent_run.prompt_for_issue).to include("Work on #{issue.title}\n\n# Criterion-Level Verification")
        expect(agent_run.prompt_for_issue).to include("# Available Services")
      end
    end

    context "with scope analysis" do
      it "includes scope_analysis in the result when issue has a body" do
        issue.update!(body: <<~TEXT)
          Redesign the notification system. Create models, controllers, views,
          services, and migrations. Add authentication, authorization, and
          background jobs. Refactor the existing code.
        TEXT

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:scope_analysis]).to be_present
        expect(result[:scope_analysis][:confidence]).to be_a(Float)
        expect(result[:scope_analysis][:should_decompose]).to be(true).or be(false)
        expect(result[:scope_analysis][:sub_components]).to be_an(Array)
      end

      it "returns nil scope_analysis when no issue is present" do
        result = activity.execute(
          project_id: project.id,
          issue_id: nil,
          custom_prompt: "Do something"
        )

        expect(result[:scope_analysis]).to be_nil
      end

      it "returns nil scope_analysis when issue body is blank" do
        issue.update!(body: "")

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:scope_analysis]).to be_nil
      end
    end

    context "with agent_run_id (resuming queued run)" do
      it "refreshes a queued run without changing status" do
        queued_run = create(:agent_run, :queued, project: project, issue: issue)

        result = activity.execute(agent_run_id: queued_run.id, project_id: project.id)

        expect(result[:agent_run_id]).to eq(queued_run.id)
        expect(queued_run.reload.status).to eq("queued")
      end

      it "updates issue paid_state to in_progress" do
        queued_run = create(:agent_run, :queued, project: project, issue: issue)

        activity.execute(agent_run_id: queued_run.id, project_id: project.id)

        expect(issue.reload.paid_state).to eq("in_progress")
      end

      it "does not change status for claimed queued runs" do
        claimed_run = create(:agent_run, :queued, project: project, issue: issue, temporal_workflow_id: "wf-123")

        result = activity.execute(agent_run_id: claimed_run.id, project_id: project.id)

        expect(result[:agent_run_id]).to eq(claimed_run.id)
        expect(claimed_run.reload.status).to eq("queued")
      end

      # @spec RUNNER-FALLBACK-028
      it "preserves the admitted runner when the default changes before startup" do
        claude_runner = project.created_by.runners.find_by!(runner_key: "claude")
        codex_runner = create(:runner, user: project.created_by, runner_key: "codex")
        claimed_run = create(
          :agent_run,
          :queued,
          project: project,
          issue: issue,
          temporal_workflow_id: "wf-123",
          trigger_type: "automatic",
          runner: claude_runner,
          agent_type: "claude_code"
        )
        project.created_by.settings.update!(default_agent_runner: codex_runner.routing_key)

        activity.execute(agent_run_id: claimed_run.id, project_id: project.id)

        claimed_run.reload
        expect(claimed_run.status).to eq("queued")
        expect(claimed_run.runner).to eq(claude_runner)
        expect(claimed_run.agent_type).to eq("claude_code")
      end

      it "refreshes automatic queued runs to the current primary runner before starting" do
        claude_runner = project.created_by.runners.find_by!(runner_key: "claude")
        codex_runner = create(:runner, user: project.created_by, runner_key: "codex")
        queued_run = create(
          :agent_run,
          :queued,
          project: project,
          issue: issue,
          trigger_type: "automatic",
          runner: claude_runner,
          agent_type: "claude_code"
        )
        project.created_by.settings.update!(default_agent_runner: codex_runner.routing_key)

        activity.execute(agent_run_id: queued_run.id, project_id: project.id)

        queued_run.reload
        expect(queued_run.status).to eq("queued")
        expect(queued_run.runner).to eq(codex_runner)
        expect(queued_run.agent_type).to eq("codex")
      end

      it "preserves manual queued runs when resuming" do
        claude_runner = project.created_by.runners.find_by!(runner_key: "claude")
        codex_runner = create(:runner, user: project.created_by, runner_key: "codex")
        queued_run = create(
          :agent_run,
          :queued,
          project: project,
          issue: issue,
          trigger_type: "manual",
          runner: claude_runner,
          agent_type: "claude_code"
        )
        project.created_by.settings.update!(default_agent_runner: codex_runner.routing_key)

        activity.execute(agent_run_id: queued_run.id, project_id: project.id)

        queued_run.reload
        expect(queued_run.status).to eq("queued")
        expect(queued_run.runner).to eq(claude_runner)
        expect(queued_run.agent_type).to eq("claude_code")
      end
    end
  end

  describe "orchestration strategy selection" do
    def create_issue_execution_strategy(**attrs)
      strategy = create(:strategy, :global, decision_type: "issue_execution", selection_rules: {}, **attrs)
      reviewer = create(:user, account: strategy.account || create(:account))
      version = strategy.create_version!(
        content: { "focus_override" => "ci_fix" },
        provenance: { "source" => "seed" },
        promotion_state: "active",
        created_by: "seed",
        promoted_at: Time.current,
        promoted_by_user: reviewer
      )
      strategy.update!(current_version: version)
      strategy
    end

    it "logs an OrchestrationDecision with fallback status when no strategy matches" do
      result = activity.execute(project_id: project.id, issue_id: issue.id)
      agent_run = AgentRun.find(result[:agent_run_id])

      decision = agent_run.orchestration_decisions.find_by(decision_type: "issue_execution")
      expect(decision).to be_present
      expect(decision.actor).to eq("Activities::CreateAgentRunActivity")
      expect(decision.context["decision_status"]).to eq("noop")
      expect(decision.context["scope"]).to eq("fallback")
      expect(decision.strategy_version).to be_nil
    end

    it "logs an OrchestrationDecision linking the matched strategy version" do
      strategy = create_issue_execution_strategy

      result = activity.execute(project_id: project.id, issue_id: issue.id)
      agent_run = AgentRun.find(result[:agent_run_id])

      decision = agent_run.orchestration_decisions.find_by(decision_type: "issue_execution")
      expect(decision).to be_present
      expect(decision.context["decision_status"]).to eq("applied")
      expect(decision.context["scope"]).to eq("global")
      expect(decision.strategy_version).to eq(strategy.current_version)
      expect(decision.outputs).to eq({ "focus_override" => "ci_fix" })
    end

    it "records inputs capturing the run context" do
      result = activity.execute(project_id: project.id, issue_id: issue.id)
      agent_run = AgentRun.find(result[:agent_run_id])

      decision = agent_run.orchestration_decisions.find_by(decision_type: "issue_execution")
      expect(decision.inputs).to include(
        "goal" => agent_run.goal,
        "agent_type" => agent_run.agent_type,
        "focus" => agent_run.focus
      )
    end

    it "continues run creation even if strategy selection raises" do
      allow(Strategies::Select).to receive(:call).and_raise(RuntimeError, "strategy db error")

      expect { activity.execute(project_id: project.id, issue_id: issue.id) }.not_to raise_error
      expect(AgentRun.where(project: project)).to exist
    end

    context "when resuming a queued run" do
      it "logs an OrchestrationDecision for the resumed run" do
        queued_run = create(:agent_run, :queued, project: project, issue: issue)

        activity.execute(agent_run_id: queued_run.id)

        decision = queued_run.orchestration_decisions.find_by(decision_type: "issue_execution")
        expect(decision).to be_present
        expect(decision.actor).to eq("Activities::CreateAgentRunActivity")
      end
    end
  end

  describe "create_feature needs-input flow" do
    let(:feature_issue) { create(:issue, project: project, title: "[Feature] Add dark mode", body: "Need dark mode") }

    before do
      allow(Prompts::BuildForCreateFeature).to receive(:call).and_return("feature prompt")
      stub_request(:get, %r{api\.github\.com/repos/.*/issues/.*/comments})
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })
      stub_request(:post, %r{api\.github\.com/repos/.*/issues/.*/comments}).to_return(status: 200, body: "{}")
      stub_request(:post, %r{api\.github\.com/repos/.*/issues/.*/labels}).to_return(status: 200, body: "[]")
      allow(Projects::EnsureStandardLabels).to receive(:call_best_effort)
    end

    # @spec FEATURE-CREATION-001
    it "pauses only when semantic assessment identifies unresolved feature intent" do
      agent_run = create(:agent_run, :queued, :create_feature_goal, project: project, issue: feature_issue)
      agent_run.update!(external_metadata: { "feature_brief" => { "title" => "Add dark mode", "problem" => "Need dark mode" } })
      allow(Features::ClarifyingQuestions::Analyze).to receive(:call).and_return(
        Features::ClarifyingQuestions::Analyze::Result.new(
          ready: false,
          questions: [ "The settings UI already persists preferences. Should dark mode follow the system preference until a user chooses an override?" ],
          feature_brief: agent_run.external_metadata.fetch("feature_brief")
        )
      )

      result = activity.execute(agent_run_id: agent_run.id)

      expect(result[:paused]).to be true
      expect(result[:agent_run_id]).to eq(agent_run.id)
      expect(agent_run.reload.status).to eq("paused")
    end

    it "persists tailored clarifying questions locally for the dashboard" do
      agent_run = create(:agent_run, :queued, :create_feature_goal, project: project, issue: feature_issue)
      agent_run.update!(external_metadata: { "feature_brief" => { "title" => "Add dark mode", "problem" => "Need dark mode" } })
      question = "The application has a settings page but no theme policy. Should a saved user choice override the operating-system preference?"
      allow(Features::ClarifyingQuestions::Analyze).to receive(:call).and_return(
        Features::ClarifyingQuestions::Analyze::Result.new(ready: false, questions: [ question ], feature_brief: agent_run.external_metadata.fetch("feature_brief"))
      )

      activity.execute(agent_run_id: agent_run.id)

      expect(feature_issue.reload.needs_input_questions).to eq([ question ])
    end

    it "keeps upstream clarification state local without mutating the issue" do # @spec UPSTREAM-ISSUE-004
      project.update!(
        pr_target: "upstream", upstream_full_name: "acme/widgets",
        auto_add_labels_enabled: false, inherit_priority_labels: false, auto_fix_merge_conflicts: false
      )
      question = "Which rollout policy should the implementation use?"
      feature_brief = { "title" => "Add dark mode", "problem" => "Need dark mode" }
      agent_run = create(:agent_run, :queued, :create_feature_goal, project: project, issue: feature_issue,
        external_metadata: { "feature_brief" => feature_brief })
      allow(Features::ClarifyingQuestions::Analyze).to receive(:call).and_return(
        Features::ClarifyingQuestions::Analyze::Result.new(
          ready: false,
          questions: [ question ],
          feature_brief: feature_brief
        )
      )

      activity.execute(agent_run_id: agent_run.id)

      expect(feature_issue.reload.needs_input_questions).to eq([ question ])
      expect(a_request(:post, %r{api\.github\.com/repos/.*/issues/.*/comments})).not_to have_been_made
      expect(a_request(:post, %r{api\.github\.com/repos/.*/issues/.*/labels})).not_to have_been_made
    end

    # @spec TEMPORAL-ORCHESTRATION-007
    it "reconciles a posted clarification round instead of posting it again" do
      round_id = "clarification-round"
      brief = { "title" => "Add dark mode", "problem" => "Need dark mode" }
      agent_run = create(:agent_run, :queued, :create_feature_goal, project: project, issue: feature_issue,
        external_metadata: { "feature_brief" => brief, "feature_clarification_round_id" => round_id })
      allow(Features::ClarifyingQuestions::Analyze).to receive(:call).and_return(
        Features::ClarifyingQuestions::Analyze::Result.new(
          ready: false,
          questions: [ "The settings UI already persists preferences. Should dark mode follow the system preference until a user chooses an override?" ],
          feature_brief: brief
        )
      )
      stub_request(:get, %r{api\.github\.com/repos/.*/issues/.*/comments})
        .to_return(status: 200, body: [ { body: "<!-- paid:create-feature-clarification:#{round_id} -->" } ].to_json,
          headers: { "Content-Type" => "application/json" })

      activity.execute(agent_run_id: agent_run.id)

      expect(a_request(:post, %r{api\.github\.com/repos/.*/issues/.*/comments})).not_to have_been_made
      expect(feature_issue.reload.needs_input_questions).to be_present
    end

    # @spec GH-LABELS-001
    it "syncs the standard label catalog before applying the needs-input label" do
      agent_run = create(:agent_run, :queued, :create_feature_goal, project: project, issue: feature_issue)
      agent_run.update!(external_metadata: { "feature_brief" => { "title" => "Add dark mode", "problem" => "Need dark mode" } })
      allow(Features::ClarifyingQuestions::Analyze).to receive(:call).and_return(
        Features::ClarifyingQuestions::Analyze::Result.new(ready: false, questions: [ "Which users should receive the first rollout?" ], feature_brief: agent_run.external_metadata.fetch("feature_brief"))
      )

      activity.execute(agent_run_id: agent_run.id)

      expect(Projects::EnsureStandardLabels).to have_received(:call_best_effort).with(project: project, logger: anything)
    end

    it "continues when a detailed prose description is assessed as ready" do
      full_brief = { "title" => "Add dark mode", "problem" => "Add a persistent dark-mode setting across all pages, respect system preference by default, and cover visual regression testing." }
      agent_run = create(:agent_run, :queued, :create_feature_goal, project: project, issue: feature_issue)
      agent_run.update!(external_metadata: { "feature_brief" => full_brief })
      allow(Features::ClarifyingQuestions::Analyze).to receive(:call).and_return(
        Features::ClarifyingQuestions::Analyze::Result.new(ready: true, questions: [], feature_brief: full_brief)
      )

      result = activity.execute(agent_run_id: agent_run.id)

      expect(result[:paused]).to be_falsey
    end

    describe "#build_feature_clarifying_questions_comment" do
      it "preserves generated question context in the enhancement comment shape" do
        question = "The repository uses both account and project owners. Which owner should hold the GitHub App installation?"
        comment = activity.send(:build_feature_clarifying_questions_comment, [ question ])

        expect(comment).to include("<!-- paid:enhance-issue -->")
        expect(comment).to include("## Clarifying questions")
        expect(comment).to include(question)
      end
    end
  end

  def expect_requested_provider_decision(decision:, runner_id:, runner_key:, agent_type:)
    expect(decision).to be_present
    expect(decision.context).to include(
      "decision_status" => "applied",
      "issue_id" => issue.id
    )
    expect(decision.inputs.dig("requested_selection", "runner_id")).to eq(runner_id)
    expect(decision.inputs.dig("repository", "full_name")).to eq(project.full_name)
    expect(decision.outputs).to include(
      "outcome" => "selected",
      "selection" => include(
        "runner_id" => runner_id,
        "provider_key" => runner_key,
        "agent_type" => agent_type,
        "candidates" => include(
          include("rank" => 1, "selected" => true, "runner_id" => runner_id, "provider_key" => runner_key)
        )
      )
    )
  end

  def expect_failed_provider_decision(decision:, runner_id:)
    expect(decision.agent_run_id).to be_nil
    expect(decision.decision_type).to eq("select_agent")
    expect(decision.context["decision_status"]).to eq("failed")
    expect(decision.inputs.dig("requested_selection", "runner_id")).to eq(runner_id)
    expect(decision.outputs["error"]).to include(
      "class" => "Temporalio::Error::ApplicationError",
      "message" => include("runner_id=#{runner_id}")
    )
  end
end
