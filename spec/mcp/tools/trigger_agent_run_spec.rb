# frozen_string_literal: true

require "rails_helper"

RSpec.describe Tools::TriggerAgentRun do
  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, :with_default_runner, account: account) }
  let(:session) { create(:chat_session, account: account, created_by: user) }
  let(:tool) { described_class.new(user: user, session: session) }

  describe ".write_operation?" do
    it "returns true" do
      expect(described_class.write_operation?).to be(true)
    end
  end

  describe ".input_schema" do
    # @spec CHAT-API-020
    it "uses an OpenAI-compatible object root" do
      schema = described_class.input_schema

      expect(schema[:type]).to eq("object")
      expect(schema).not_to include(:oneOf, :anyOf, :allOf, :enum, :const, :not)
    end

    # @spec LAYERED-VERIFY-012
    it "does not advertise layered-verification goals through the generic tool" do
      goals = described_class.input_schema.dig(:properties, :goal, :enum)

      expect(goals).not_to include(*AgentRun::LAYERED_VERIFICATION_GOALS)
    end

    it "offers the shared continuation authorization contract" do # @spec AUTOMATION-PHASES-010
      properties = described_class.input_schema.fetch(:properties)

      expect(properties).to include(:continuation_authorized, :continuation_endpoint, :continuation_notice_signature)
    end
  end

  describe "#call" do
    let(:project) { create(:project, account: account, created_by: user) }
    let(:issue) { create(:issue, project: project) }

    # @spec RUNNER-FALLBACK-016
    it "creates a selected-only run using an enabled owned runner" do
      runner = project.effective_owner.runners.find_by!(runner_key: "claude")

      result = tool.call(project_id: project.id, issue_id: issue.id, confirmed: true,
        runner_id: runner.id, selected_runner_only: true)

      run = AgentRun.find(result.fetch(:id))
      expect(run.runner).to eq(runner)
      expect(run).to be_selected_runner_only
      expect(result).to include(runner_id: runner.id, selected_runner_only: true)
    end

    # @spec RUNNER-FALLBACK-016
    it "rejects a non-boolean runner restriction" do
      expect do
        tool.call(project_id: project.id, issue_id: issue.id, confirmed: true, selected_runner_only: "false")
      end.to raise_error(ArgumentError, /must be a boolean/)
    end

    # @spec RUNNER-FALLBACK-016
    it "requires an explicit runner for selected-only routing" do
      expect do
        tool.call(project_id: project.id, issue_id: issue.id, confirmed: true, selected_runner_only: true)
      end.to raise_error(ArgumentError, /runner_id/)
      expect(AgentRun.where(issue: issue)).to be_empty
    end

    # @spec RUNNER-FALLBACK-016
    it "rejects a runner owned by another user" do
      other = create(:user, :with_default_runner, account: account)
      runner = other.runners.find_by!(runner_key: "claude")

      expect do
        tool.call(project_id: project.id, issue_id: issue.id, confirmed: true,
          runner_id: runner.id, selected_runner_only: true)
      end.to raise_error(ActiveRecord::RecordNotFound)
      expect(AgentRun.where(issue: issue)).to be_empty
    end

    # @spec RUNNER-FALLBACK-016
    it "rejects a disabled runner" do
      owner = project.effective_owner
      runner = create(:runner, user: owner, runner_key: "codex", enabled_for_agent_runs: false)

      expect do
        tool.call(project_id: project.id, issue_id: issue.id, confirmed: true,
          runner_id: runner.id, selected_runner_only: true)
      end.to raise_error(ArgumentError, /not enabled/)
      expect(AgentRun.where(issue: issue)).to be_empty
    end

    # @spec RUNNER-FALLBACK-016
    it "persists an explicit host alongside selected-only routing" do
      runner = project.effective_owner.runners.find_by!(runner_key: "claude")
      host = create(:docker_host, :local, account: account)
      create(:runner_credential, account: account, created_by: project.effective_owner,
        runner_key: "claude", token: JSON.generate(
          "claudeAiOauth" => {
            "accessToken" => "managed-access", "refreshToken" => "managed-refresh",
            "expiresAt" => 12.hours.from_now.iso8601
          }
        ))

      result = tool.call(project_id: project.id, issue_id: issue.id, confirmed: true,
        runner_id: runner.id, selected_runner_only: true, container_host: host.identifier)

      run = AgentRun.find(result.fetch(:id))
      expect(run.container_host).to eq(host.identifier)
      expect(run.external_metadata).to include(
        "runner_selection_mode" => "selected_only",
        "container_host_selection" => { "explicit_host" => host.identifier }
      )
    end

    it "creates an agent run when confirmed" do
      result = tool.call(project_id: project.id, issue_id: issue.id, confirmed: true)

      expect(result[:status]).to eq("queued")
      expect(result[:goal]).to eq("create_pr")
      expect(result[:issue_id]).to eq(issue.id)

      run = AgentRun.find(result[:id])
      expect(run.agent_type).to be_present
      expect(run.source_pull_request_number).to be_nil
    end

    # @spec CHAT-TOOL-CONFIRMATION-005
    it "binds a confirmed review to the selected pull request" do
      pr = create(:issue, :pull_request, project:, github_number: 5899)

      result = tool.call(project_id: project.id, issue_id: pr.id, goal: "review", confirmed: true)

      expect(AgentRun.find(result.fetch(:id))).to have_attributes(
        goal: "review", source_pull_request_number: 5899, issue_id: pr.id,
        initiating_user_id: user.id, status: "queued", trigger_type: "manual"
      )
      expect(ProcessRunQueueJob).to have_been_enqueued
    end

    # @spec CONTAINER-RUNTIME-067
    it "retains a registered prepared image for one confirmed PR review" do
      FeatureFlags.enable!(:prepared_review_dependencies, project: project)
      dependency_build = create(:review_dependency_build, project: project, user: user, status: "succeeded",
        receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" })
      image = create(:agent_image, :arm64, account: account, provenance: { "review_dependencies" => dependency_build.manifest })
      dependency_build.update!(agent_image: image)
      pr = create(:issue, :pull_request, project: project)

      result = tool.call(project_id: project.id, issue_id: pr.id, goal: "review", confirmed: true, prepared_review_image_id: image.id)

      snapshot = AgentRun.find(result.fetch(:id)).external_metadata.fetch("review_dependency_image")
      expect(snapshot).to include("agent_image_id" => image.id, "build_id" => dependency_build.id, "manifest" => dependency_build.manifest)
      expect(ProcessRunQueueJob).to have_been_enqueued
    end

    # @spec CONTAINER-RUNTIME-069
    it "rejects prepared images for coding without creating a run" do
      expect {
        tool.call(project_id: project.id, issue_id: issue.id, confirmed: true, prepared_review_image_id: 1)
      }.to raise_error(ArgumentError, /PR review/)
      expect(AgentRun.where(project: project)).to be_empty
    end

    # @spec CHAT-TOOL-CONFIRMATION-005
    it "rejects an ordinary issue review before activating it or creating a run" do
      allow(Issues::ActivatePaid).to receive(:call).and_call_original

      expect {
        tool.call(project_id: project.id, issue_id: issue.id, goal: "review", confirmed: true)
      }.to raise_error(ArgumentError, /pull request/)

      expect(AgentRun.where(project:)).to be_empty
      expect(Issues::ActivatePaid).not_to have_received(:call)
    end

    # @spec CHAT-TOOL-CONFIRMATION-005
    it "rejects another project's pull request" do
      other_project = create(:project, account:)
      pr = create(:issue, :pull_request, project: other_project)

      expect {
        tool.call(project_id: project.id, issue_id: pr.id, goal: "review", confirmed: true)
      }.to raise_error(ActiveRecord::RecordNotFound)

      expect(AgentRun.where(project:)).to be_empty
    end

    # @spec CHAT-API-020
    it "attaches the selected pull request to a confirmed review run" do
      pull_request = create(:issue, project: project, is_pull_request: true)

      result = tool.call(project_id: project.id, issue_id: pull_request.id, goal: "review", confirmed: true)

      expect(AgentRun.find(result.fetch(:id))).to have_attributes(
        issue: pull_request, source_pull_request_number: pull_request.github_number,
        goal: "review", status: "queued", initiating_user: user
      )
      expect(ProcessRunQueueJob).to have_been_enqueued
    end

    # @spec CHAT-API-020
    it "rejects review requests for ordinary issues before activating them" do
      project.update!(label_integration_mode: "ignored")
      activation = issue.paid_activation_state

      expect {
        expect {
          tool.call(project_id: project.id, issue_id: issue.id, goal: "review", confirmed: true)
        }.to raise_error(ArgumentError, "Select an existing pull request for review.")
      }.not_to change(AgentRun, :count)
      expect(issue.reload.paid_activation_state).to eq(activation)
    end

    # @spec CHAT-API-020
    it "rejects review requests with only a custom prompt" do
      expect {
        expect {
          tool.call(project_id: project.id, goal: "review", custom_prompt: "Review this code", confirmed: true)
        }.to raise_error(ArgumentError, "Select an existing pull request for review.")
      }.not_to change(AgentRun, :count)
    end

    # @spec CHAT-API-020
    it "reports an active review attached only by pull request number" do
      pull_request = create(:issue, project: project, is_pull_request: true)
      create(:agent_run, project: project, goal: "review", source_pull_request_number: pull_request.github_number, status: "queued")

      expect {
        expect {
          tool.call(project_id: project.id, issue_id: pull_request.id, goal: "review", confirmed: true)
        }.to raise_error(ArgumentError, "An agent run is already queued or in progress for this issue")
      }.not_to change(AgentRun, :count)
    end

    [ :issue, :source_pull_request_number ].each do |identity|
      # @spec CHAT-API-020
      it "rejects a review while a coding run holds the PR by #{identity}" do
        project.update!(label_integration_mode: "ignored")
        pull_request = create(:issue, project: project, is_pull_request: true)
        attributes = identity == :issue ? { issue: pull_request } : { source_pull_request_number: pull_request.github_number }
        create(:agent_run, project: project, goal: "create_pr", status: "queued", **attributes)
        activation = pull_request.paid_activation_state

        expect {
          expect {
            tool.call(project_id: project.id, issue_id: pull_request.id, goal: "review", confirmed: true)
          }.to raise_error(ArgumentError, "An agent run is already queued or in progress for this issue")
        }.not_to change(AgentRun, :count)
        expect(pull_request.reload.paid_activation_state).to eq(activation)
      end
    end

    # @spec CHAT-API-020
    it "allows a review after the PR coding run has completed" do
      pull_request = create(:issue, project: project, is_pull_request: true)
      create(:agent_run, :completed, project: project, source_pull_request_number: pull_request.github_number)

      result = tool.call(project_id: project.id, issue_id: pull_request.id, goal: "review", confirmed: true)

      expect(AgentRun.find(result.fetch(:id))).to have_attributes(goal: "review", status: "queued")
    end

    it "creates a scoped continuation grant and returns the effective-policy notice" do # @spec AUTOMATION-PHASES-005 @spec AUTOMATION-PHASES-010
      FeatureFlags.enable!(:automation_phases, project:)
      project.update!(Automation::PhaseSettings::SETTINGS_KEY => {
        Automation::PhaseSettings::PHASES_KEY => { "coding" => false, "merge" => true },
        Automation::PhaseSettings::RELEASE_KEY => false,
        Automation::PhaseSettings::DEPLOYMENT_KEY => false
      })
      plan = Automation::ManualStart::Plan.call(project:, user:, phase: "coding")

      result = tool.call(
        project_id: project.id, issue_id: issue.id, confirmed: true,
        continuation_authorized: true, continuation_endpoint: "coding",
        continuation_notice_signature: plan.signature
      )

      expect(WorkItemContinuationGrant.last).to have_attributes(issue:, start_phase: "coding", endpoint: "coding", created_by: user)
      expect(result.fetch(:effective_policy_notice)).to include("Merge phase setting")
    end

    it "names the selected endpoint even when no later phase is project-enabled" do # @spec AUTOMATION-PHASES-010
      FeatureFlags.enable!(:automation_phases, project:)
      project.update!(Automation::PhaseSettings::SETTINGS_KEY => {
        Automation::PhaseSettings::PHASES_KEY => { "coding" => true, "merge" => false },
        Automation::PhaseSettings::RELEASE_KEY => false,
        Automation::PhaseSettings::DEPLOYMENT_KEY => false
      })
      plan = Automation::ManualStart::Plan.call(project:, user:, phase: "coding")

      result = tool.call(
        project_id: project.id, issue_id: issue.id, confirmed: true,
        continuation_authorized: true, continuation_endpoint: "coding",
        continuation_notice_signature: plan.signature
      )

      notice = result.fetch(:effective_policy_notice)
      expect(notice).to include("You selected automation through Coding.")
      expect(notice).to include("Paid stops after the action you selected")
    end

    it "names the selected endpoint in the review payload when policy changed since the notice" do # @spec AUTOMATION-PHASES-010 @spec AUTOMATION-PHASES-011
      FeatureFlags.enable!(:automation_phases, project:)
      project.update!(Automation::PhaseSettings::SETTINGS_KEY => {
        Automation::PhaseSettings::PHASES_KEY => { "coding" => true, "merge" => false },
        Automation::PhaseSettings::RELEASE_KEY => false,
        Automation::PhaseSettings::DEPLOYMENT_KEY => false
      })

      result = tool.call(
        project_id: project.id, issue_id: issue.id, confirmed: true,
        continuation_authorized: true, continuation_endpoint: "coding",
        continuation_notice_signature: "stale-signature"
      )

      expect(result).to include(review_required: true)
      notice = result.fetch(:effective_policy_notice)
      expect(notice).to include("You selected automation through Coding.")
      expect(notice).to include("Paid stops after the action you selected")
    end

    it "returns an actionable error when the caller cannot delegate merge" do # @spec AUTOMATION-PHASES-009
      FeatureFlags.enable!(:automation_phases, project:)
      member = create(:user, :member, account:)
      member_tool = described_class.new(user: member, session:)
      plan = Automation::ManualStart::Plan.call(project:, user: member, phase: "coding", endpoint: "merge")

      expect {
        member_tool.call(
          project_id: project.id, issue_id: issue.id, confirmed: true,
          continuation_authorized: true, continuation_endpoint: "merge",
          continuation_notice_signature: plan.signature
        )
      }.to raise_error(ArgumentError, "You do not have permission to delegate merging for this project.")
    end

    it "returns an actionable error for an endpoint unavailable to the selected goal" do # @spec AUTOMATION-PHASES-010
      FeatureFlags.enable!(:automation_phases, project:)
      plan = Automation::ManualStart::Plan.call(project:, user:, phase: "coding")

      expect {
        tool.call(
          project_id: project.id, issue_id: issue.id, confirmed: true,
          continuation_endpoint: "issue_preparation", continuation_notice_signature: plan.signature
        )
      }.to raise_error(ArgumentError, "Choose a continuation endpoint offered for this action.")
    end

    it "returns an actionable error and creates no run when a grant has no work item" do # @spec AUTOMATION-PHASES-005
      FeatureFlags.enable!(:automation_phases, project:)
      plan = Automation::ManualStart::Plan.call(project:, user:, phase: "coding")

      expect {
        expect {
          tool.call(
            project_id: project.id, goal: "create_issue", custom_prompt: "Investigate flaky builds.", confirmed: true,
            continuation_authorized: true, continuation_endpoint: "coding",
            continuation_notice_signature: plan.signature
          )
        }.to raise_error(ArgumentError, "Select an issue or pull request to authorize automatic continuation.")
      }.not_to change(AgentRun, :count)
    end

    it "enqueues ProcessRunQueueJob" do
      expect {
        tool.call(project_id: project.id, issue_id: issue.id, confirmed: true)
      }.to have_enqueued_job(ProcessRunQueueJob)
    end

    it "raises when not confirmed" do
      expect {
        tool.call(project_id: project.id, issue_id: issue.id, confirmed: false)
      }.to raise_error(ArgumentError, /Confirmation required/)
    end

    # @spec LAYERED-VERIFY-012
    it "rejects layered-verification goals even when callers bypass the schema" do
      AgentRun::LAYERED_VERIFICATION_GOALS.each do |goal|
        expect {
          tool.call(project_id: project.id, goal: goal, custom_prompt: "Audit payment authorization.", confirmed: true)
        }.to raise_error(ArgumentError, /dedicated entry point/)
      end
    end

    # @spec CHAT-TOOL-CONFIRMATION-003
    it "raises an argument error when project_id is missing" do
      expect {
        tool.call(confirmed: true)
      }.to raise_error(ArgumentError, "Missing required argument: project_id")
    end

    it "raises for project in another account" do
      other_project = create(:project)
      other_issue = create(:issue, project: other_project)

      expect {
        tool.call(project_id: other_project.id, issue_id: other_issue.id, confirmed: true)
      }.to raise_error(ActiveRecord::RecordNotFound)
    end

    context "with viewer role" do
      it "raises authorization error for non-member user" do
        # Ensure project exists first so its factory creates the first user (auto-owner)
        project
        viewer = create(:user, account: account)
        viewer_tool = described_class.new(user: viewer, session: session)

        expect {
          viewer_tool.call(project_id: project.id, issue_id: issue.id, confirmed: true)
        }.to raise_error(Pundit::NotAuthorizedError)
      end
    end

    it "returns an invalid params error when an active run already exists" do
      allow(AgentRun).to receive(:create!)
        .and_raise(ActiveRecord::RecordNotUnique.new("idx_agent_runs_unique_active_issue"))

      expect {
        tool.call(project_id: project.id, issue_id: issue.id, confirmed: true)
      }.to raise_error(ArgumentError, "An agent run is already queued or in progress for this issue")
    end

    context "with review depth snapshotting" do
      before { allow(Github::ReviewBotInstallationToken).to receive(:configured?).and_return(true) }

      it "snapshots the project's effective review depth preset onto the run" do # @spec REVIEW-DEPTH-006
        project.update!(review_settings: {
          "enabled" => true,
          "methods" => { "paid_agent" => { "enabled" => true, "review_depth" => "focused" } }
        })

        result = tool.call(
          project_id: project.id,
          goal: "create_issue",
          custom_prompt: "Investigate flaky review depth coverage.",
          confirmed: true
        )

        expect(AgentRun.find(result[:id]).review_depth_snapshot).to eq("focused")
      end

      it "snapshots the balanced default for unconfigured projects" do # @spec REVIEW-DEPTH-006
        result = tool.call(
          project_id: project.id,
          goal: "create_issue",
          custom_prompt: "Investigate flaky review depth coverage.",
          confirmed: true
        )

        expect(AgentRun.find(result[:id]).review_depth_snapshot).to eq("balanced")
      end
    end

    context "with goal create_issue and no issue_id" do
      it "creates an agent run from custom_prompt alone" do
        result = tool.call(
          project_id: project.id,
          goal: "create_issue",
          custom_prompt: "Fix the invisible chat popup overlay blocking clicks.",
          confirmed: true
        )

        expect(result[:status]).to eq("queued")
        expect(result[:issue_id]).to be_nil

        run = AgentRun.find(result[:id])
        expect(run.issue_id).to be_nil
        expect(run.custom_prompt).to eq("Fix the invisible chat popup overlay blocking clicks.")
      end

      # @spec CHAT-API-020
      it "rejects an agent run without an issue, prompt, or planning docs" do
        expect {
          tool.call(project_id: project.id, goal: "create_issue", confirmed: true)
        }.to raise_error(ArgumentError, "issue_id or custom_prompt is required")
      end
    end

    context "with goal create_feature" do
      # @spec FEATURE-CREATION-007
      let(:problem_framing) do
        {
          "observations" => [ "Reviewers wait for assignment context" ],
          "evidence_references" => [ "Support ticket #123" ],
          "affected_stakeholders" => [ "Reviewers", "Authors" ],
          "selected_framing" => "Reduce avoidable reviewer waiting time",
          "selected_framing_rationale" => "Waiting time dominates the review cost",
          "selected_framing_confirmed" => false,
          "alternative_framings" => [ "Increase reviewer capacity" ],
          "unresolved_assumptions" => [ "Notifications reach active reviewers" ],
          "desired_outcome" => "Review waiting time decreases",
          "reconsideration_conditions" => [ "Waiting time does not improve after adoption" ]
        }
      end

      it "stores an enriched chat brief in feature metadata instead of custom_prompt" do
        brief = {
          "title" => "Notify reviewers",
          "problem" => "Reviews wait too long",
          "problem_framing" => problem_framing
        }

        result = tool.call(
          project_id: project.id,
          goal: "create_feature",
          custom_prompt: brief.to_json,
          confirmed: true
        )

        run = AgentRun.find(result[:id])
        expect(run.custom_prompt).to be_nil
        expect(run.external_metadata["feature_brief"]).to eq(brief)
        expect(run.send(:prompt_for_goal)).to include(
          "Support ticket #123",
          "Reduce avoidable reviewer waiting time",
          "Notifications reach active reviewers",
          "Waiting time does not improve after adoption"
        )
      end

      it "renders an unconfirmed framing as proposed, never user-confirmed" do
        result = tool.call(
          project_id: project.id,
          goal: "create_feature",
          custom_prompt: { "title" => "Notify reviewers", "problem_framing" => problem_framing }.to_json,
          confirmed: true
        )

        prompt = AgentRun.find(result[:id]).send(:prompt_for_goal)
        expect(prompt).to include("Proposed selected framing (not user-confirmed")
        expect(prompt).not_to include("User-confirmed selected framing")
      end

      it "renders a framing user-confirmed only when the brief asserts the confirmation flag" do
        brief = {
          "title" => "Notify reviewers",
          "problem_framing" => problem_framing.merge("selected_framing_confirmed" => true)
        }

        result = tool.call(
          project_id: project.id,
          goal: "create_feature",
          custom_prompt: brief.to_json,
          confirmed: true
        )

        prompt = AgentRun.find(result[:id]).send(:prompt_for_goal)
        expect(prompt).to include("User-confirmed selected framing:")
        expect(prompt).not_to include("Proposed selected framing")
      end

      it "keeps an ordinary text brief on the existing create-feature path" do
        result = tool.call(
          project_id: project.id,
          goal: "create_feature",
          custom_prompt: "Add notifications so reviews happen faster",
          confirmed: true
        )

        run = AgentRun.find(result[:id])
        expect(run.custom_prompt).to be_nil
        expect(run.external_metadata["feature_brief"]).to include(
          "title" => "Add notifications so reviews happen faster",
          "problem" => "Add notifications so reviews happen faster"
        )
        expect(run.external_metadata["feature_brief"]).not_to have_key("problem_framing")
      end
    end

    context "with plan_docs for lid_planning" do
      it "stores named plan docs in external_metadata" do
        result = tool.call(
          project_id: project.id,
          goal: "lid_planning",
          custom_prompt: "Plan the auth module.",
          plan_docs: [ { "name" => "docs/rdrs/RDR-051.md" } ],
          confirmed: true
        )

        run = AgentRun.find(result[:id])
        expect(run.external_metadata["plan_docs"]).to eq(
          [ { "name" => "docs/rdrs/RDR-051.md" } ]
        )
      end

      it "filters out entries without a name" do
        result = tool.call(
          project_id: project.id,
          goal: "lid_planning",
          custom_prompt: "Plan the auth module.",
          plan_docs: [ { "name" => "docs/rdrs/RDR-051.md" }, { "path" => "no-name" } ],
          confirmed: true
        )

        run = AgentRun.find(result[:id])
        expect(run.external_metadata["plan_docs"]).to eq(
          [ { "name" => "docs/rdrs/RDR-051.md" } ]
        )
      end

      # @spec CHAT-API-020
      it "creates a run from plan_docs alone with no issue_id or custom_prompt" do
        result = tool.call(
          project_id: project.id,
          goal: "lid_planning",
          plan_docs: [ { "name" => "docs/rdrs/RDR-051.md" } ],
          confirmed: true
        )

        expect(result[:status]).to eq("queued")
        expect(result[:issue_id]).to be_nil

        run = AgentRun.find(result[:id])
        expect(run.issue_id).to be_nil
        expect(run.custom_prompt).to be_nil
        expect(run.external_metadata["plan_docs"]).to eq(
          [ { "name" => "docs/rdrs/RDR-051.md" } ]
        )
      end

      it "raises when lid_planning has no plan_docs, issue_id, or custom_prompt" do
        expect {
          tool.call(project_id: project.id, goal: "lid_planning", confirmed: true)
        }.to raise_error(ArgumentError, "issue_id or custom_prompt is required")
      end

      it "raises when plan_docs are given for a non-lid_planning goal without issue_id or custom_prompt" do
        expect {
          tool.call(
            project_id: project.id,
            goal: "create_pr",
            plan_docs: [ { "name" => "docs/rdrs/RDR-051.md" } ],
            confirmed: true
          )
        }.to raise_error(ArgumentError, "issue_id or custom_prompt is required")
      end
    end
  end
end
