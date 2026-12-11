# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Activities::DetectLabelsActivity do
  let(:activity) { described_class.new }
  let(:project) { create(:project, label_mappings: { "build" => "paid-build", "plan" => "paid-plan" }) }
  let(:github_client) { instance_double(GithubClient, issue_events: []) }

  before do
    allow(GithubClient).to receive(:new).and_return(github_client)
  end

  describe "#execute" do
    context "when issue has build label and is new" do
      let(:issue) { create(:issue, project: project, labels: [ "paid-build", "bug" ], paid_state: "new") }

      it "returns execute_agent action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("execute_agent")
        expect(result[:decisions]).to eq([ { type: "queue_create_pr_run", issue_id: issue.id } ])
        expect(result[:issue_id]).to eq(issue.id)
        expect(result[:project_id]).to eq(project.id)
      end

      it "updates paid_state to in_progress" do
        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(issue.reload.paid_state).to eq("in_progress")
      end
    end

    context "when issue has plan label and is new" do
      let(:issue) { create(:issue, project: project, labels: [ "paid-plan" ], paid_state: "new") }

      before do
        create(:docker_host, account: project.account, identifier: "remote")
        project.update!(preferred_docker_host_identifier: "remote")
      end

      # @spec CONTAINER-RUNTIME-073
      it "returns start_planning action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("start_planning")
        expect(result[:decisions]).to eq([
          { type: "start_planning", issue_id: issue.id, container_host: "remote" }
        ])
      end

      it "updates paid_state to planning" do
        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(issue.reload.paid_state).to eq("planning")
      end

      # @spec CONTAINER-RUNTIME-073 CONTAINER-RUNTIME-075
      it "limits capacity-aware placement to hosts ready for every agent runner" do
        project.account.tenant_setting!.update!(docker_host_fallback_behavior: "capacity_aware")
        create(:docker_host, account: project.account, identifier: "fallback")
        create(:docker_host, account: project.account, identifier: "restricted-only", required_infra_network_status: "failing")
        registry = Containers::HostRegistry::Registry.new(
          default_host: "remote",
          fallback_policy: "capacity_aware",
          hosts: [
            Containers::HostRegistry::HostDefinition.new(identifier: "remote", backend: nil, max_concurrent_runs: 1, fallback_enabled: true),
            Containers::HostRegistry::HostDefinition.new(identifier: "fallback", backend: nil, max_concurrent_runs: 1, fallback_enabled: true),
            Containers::HostRegistry::HostDefinition.new(identifier: "restricted-only", backend: nil, max_concurrent_runs: 1, fallback_enabled: true)
          ]
        )
        allow(Containers).to receive(:host_registry).and_return(registry)

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:decisions]).to eq([
          { type: "start_planning", issue_id: issue.id, container_hosts: %w[remote fallback] }
        ])
      end
    end

    context "when capacity-aware feature execution uses subscription credentials" do
      let(:issue) { create(:issue, project: project, labels: [ "paid-plan" ], paid_state: "new") }
      let(:runner) { project.created_by.runners.find_by!(runner_key: "claude") }

      before do
        FeatureFlags.enable!(:feature_orchestration, project: project)
        project.account.tenant_setting!.update!(docker_host_fallback_behavior: "capacity_aware")
        create(:docker_host, account: project.account, identifier: "remote")
        create(:docker_host, :local, account: project.account, identifier: "local")
        project.update!(preferred_docker_host_identifier: "remote")
        registry = Containers::HostRegistry::Registry.new(
          default_host: "remote", fallback_policy: "capacity_aware",
          hosts: %w[remote local].map do |identifier|
            Containers::HostRegistry::HostDefinition.new(identifier: identifier, backend: nil,
              max_concurrent_runs: 1, fallback_enabled: true)
          end
        )
        allow(Containers).to receive(:host_registry).and_return(registry)
      end

      # @spec CONTAINER-RUNTIME-073 CONTAINER-RUNTIME-075
      it "excludes remote fallback hosts that cannot mount the resolved runner credential" do
        runner.update!(auth_type: "subscription")

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:decisions]).to eq([
          { type: "start_planning", issue_id: issue.id, container_hosts: [ "local" ] }
        ])
      end

      # @spec CONTAINER-RUNTIME-073 CONTAINER-RUNTIME-075
      it "retains compatible remote hosts for an API-authenticated runner" do
        runner.update!(auth_type: "api_key", provider_api_key: create(:provider_api_key, user: project.created_by))

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:decisions]).to eq([
          { type: "start_planning", issue_id: issue.id, container_hosts: %w[remote local] }
        ])
      end

      # @spec CONTAINER-RUNTIME-073 CONTAINER-RUNTIME-075
      it "leaves work unclaimed when no compatible host exists and reevaluates it after recovery" do
        runner.update!(auth_type: "subscription")
        local = project.account.docker_hosts.find_by!(identifier: "local")
        local.update!(enabled: false)

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
        expect(issue.reload.paid_state).to eq("new")
        local.update!(enabled: true)
        retried = activity.execute(project_id: project.id, issue_id: issue.id)
        expect(retried[:decisions]).to eq([
          { type: "start_planning", issue_id: issue.id, container_hosts: [ "local" ] }
        ])
      end
    end

    context "when issue has build label but is already in_progress" do
      let(:issue) { create(:issue, project: project, labels: [ "paid-build" ], paid_state: "in_progress") }

      it "returns none action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end

      it "does not change paid_state" do
        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(issue.reload.paid_state).to eq("in_progress")
      end
    end

    context "when issue has build label and is in needs_input state" do
      let(:issue) { create(:issue, :needs_input, project: project, labels: [ "paid-build" ]) }

      it "returns execute_agent action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("execute_agent")
      end

      it "updates paid_state to in_progress" do
        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(issue.reload.paid_state).to eq("in_progress")
      end
    end

    context "when issue has build label and is in recommend_close state" do
      let(:issue) { create(:issue, :recommend_close, project: project, labels: [ "paid-build" ]) }

      it "returns execute_agent action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("execute_agent")
      end

      it "updates paid_state to in_progress" do
        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(issue.reload.paid_state).to eq("in_progress")
      end
    end

    context "when issue has no matching labels" do
      let(:issue) { create(:issue, project: project, labels: [ "bug", "enhancement" ], paid_state: "new") }

      it "returns none action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end
    end

    context "when project has no label mappings" do
      let(:project) { create(:project, label_mappings: {}) }
      let(:issue) { create(:issue, project: project, labels: [ "paid-build" ], paid_state: "new") }

      it "returns none action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end
    end

    context "when build label takes priority over plan label" do
      let(:issue) { create(:issue, project: project, labels: [ "paid-build", "paid-plan" ], paid_state: "new") }

      it "returns execute_agent action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("execute_agent")
      end
    end

    context "when issue has open dependencies" do
      let(:issue) { create(:issue, project: project, labels: [ "paid-build" ], paid_state: "new") }
      let(:blocking_issue) { create(:issue, project: project, github_state: "open") }

      before do
        create(:issue_dependency, issue: issue, depends_on_issue: blocking_issue)
      end

      it "returns none action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end

      it "does not change paid_state" do
        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(issue.reload.paid_state).to eq("new")
      end

      it "logs blocking issue numbers" do
        allow(Rails.logger).to receive(:info)

        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(Rails.logger).to have_received(:info).with(
          hash_including(
            message: "github_sync.blocked_by_dependencies",
            blocking_issues: [ blocking_issue.github_number ],
            blocking_issues_count: 1,
            blocking_issues_truncated: false
          )
        )
      end
    end

    context "when issue has mixed open and closed dependencies" do
      let(:issue) { create(:issue, project: project, labels: [ "paid-build" ], paid_state: "new") }
      let(:closed_dep) { create(:issue, project: project, github_state: "closed") }
      let(:open_dep) { create(:issue, project: project, github_state: "open") }

      before do
        create(:issue_dependency, issue: issue, depends_on_issue: closed_dep)
        create(:issue_dependency, issue: issue, depends_on_issue: open_dep)
      end

      it "returns none action (all dependencies must be closed)" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end
    end

    context "when issue dependencies are all closed" do
      let(:issue) { create(:issue, project: project, labels: [ "paid-build" ], paid_state: "new") }
      let(:closed_dep) { create(:issue, project: project, github_state: "closed") }

      before do
        create(:issue_dependency, issue: issue, depends_on_issue: closed_dep)
      end

      it "returns execute_agent action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("execute_agent")
      end
    end

    context "when plan label issue has open dependencies" do
      let(:issue) { create(:issue, project: project, labels: [ "paid-plan" ], paid_state: "new") }
      let(:blocking_issue) { create(:issue, project: project, github_state: "open") }

      before do
        create(:issue_dependency, issue: issue, depends_on_issue: blocking_issue)
      end

      it "returns none action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end

      it "does not change paid_state" do
        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(issue.reload.paid_state).to eq("new")
      end
    end

    context "when automation_on_label_enabled and issue has automation label" do
      let(:project) do
        create(:project, label_mappings: {}, automation_on_label_enabled: true, automation_label_name: "my-auto")
      end
      let(:issue) { create(:issue, project: project, labels: [ "my-auto" ], paid_state: "new") }

      before do
        # The automation label is the auto-pick activation label, so trigger
        # authorization replays its label events; a label applied by the
        # trusted creator is trusted.
        allow(Automation::LabelPolicy).to receive(:trusted_user_added_label?)
          .with(project, issue, "my-auto").and_return(true)
      end

      it "returns execute_agent action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("execute_agent")
      end

      it "does not include source_pull_request_number for issues" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result).not_to have_key(:source_pull_request_number)
      end

      it "updates paid_state to in_progress" do
        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(issue.reload.paid_state).to eq("in_progress")
      end
    end

    context "when automation_on_label_enabled and a pull request has automation label" do
      let(:project) do
        create(:project, label_mappings: {}, automation_on_label_enabled: true, automation_label_name: "my-auto")
      end
      let(:pull_request) do
        create(:issue, project: project, labels: [ "my-auto" ], paid_state: "new",
               is_pull_request: true, github_number: 42)
      end

      it "returns none action" do
        result = activity.execute(project_id: project.id, issue_id: pull_request.id)

        expect(result[:action]).to eq("none")
      end

      it "does not update paid_state" do
        activity.execute(project_id: project.id, issue_id: pull_request.id)

        expect(pull_request.reload.paid_state).to eq("new")
      end
    end

    context "when automation_on_label_enabled is false" do
      let(:project) do
        create(:project, label_mappings: {}, automation_on_label_enabled: false, automation_label_name: "my-auto")
      end
      let(:issue) { create(:issue, project: project, labels: [ "my-auto" ], paid_state: "new") }

      it "returns none action even with matching automation label" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end
    end

    context "when auto-pick is off but a trusted paid-in-full label is present" do
      let(:project) { create(:project, auto_pick_enabled: false, auto_enhance_enabled: false, label_mappings: {}) }
      let(:issue) do
        create(:issue, project: project, labels: [ project.feature_activation_label_for("paid_in_full") ], paid_state: "new")
      end

      before do
        allow(Automation::LabelPolicy).to receive(:trusted_user_added_label?)
          .with(project, issue, project.feature_activation_label_for("paid_in_full")).and_return(true)
      end

      it "returns execute_agent action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("execute_agent")
        expect(result[:decisions]).to eq([ { type: "queue_analyze_issue_run", issue_id: issue.id } ])
      end

      # @spec AUTOMATION-ACTIVATION-003
      it "returns none when automation_on_label_enabled is off" do
        project.update!(automation_on_label_enabled: false)

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end

      # @spec AUTOMATION-ACTIVATION-004
      it "returns none when a skip label is also present" do
        issue.update!(labels: issue.labels + [ "planning" ])

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end

      # @spec AUTOMATION-ACTIVATION-006
      it "returns none when no trusted user added the activation label" do
        allow(Automation::LabelPolicy).to receive(:trusted_user_added_label?).and_return(false)

        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end
    end

    context "when automation_on_label_enabled but issue lacks the automation label" do
      let(:project) do
        create(:project, label_mappings: {}, automation_on_label_enabled: true, automation_label_name: "my-auto")
      end
      let(:issue) { create(:issue, project: project, labels: [ "bug" ], paid_state: "new") }

      it "returns none action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end
    end

    context "when a pull request with build label has no scan data" do
      let(:pull_request) do
        create(:issue, project: project, labels: [ "paid-build" ], paid_state: "new",
               is_pull_request: true, github_number: 99)
      end

      it "returns noop because the PR evaluator requires scan data" do
        result = activity.execute(project_id: project.id, issue_id: pull_request.id)

        expect(result[:action]).to eq("none")
        expect(result[:decisions]).to eq([ { type: "noop" } ])
      end

      it "does not update paid_state" do
        activity.execute(project_id: project.id, issue_id: pull_request.id)

        expect(pull_request.reload.paid_state).to eq("new")
      end
    end

    context "when issue is from an untrusted user" do
      let(:issue) do
        create(:issue, project: project, labels: [ "paid-build" ], paid_state: "new",
               github_creator_login: "attacker")
      end

      it "returns none action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end

      it "does not change paid_state" do
        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(issue.reload.paid_state).to eq("new")
      end

      it "logs a warning" do
        allow(Rails.logger).to receive(:warn)

        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(Rails.logger).to have_received(:warn).with(
          hash_including(
            message: "github_sync.untrusted_issue_blocked",
            creator: "attacker",
            label: "paid-build"
          )
        )
      end
    end

    context "when issue is from an untrusted user but a trusted user added the build label" do
      let(:issue) do
        create(:issue, project: project, labels: [ "paid-build" ], paid_state: "new",
               github_creator_login: "attacker")
      end

      before do
        allow(github_client).to receive(:issue_events).with(project.full_name, issue.github_number).and_return([
          OpenStruct.new(
            event: "labeled",
            actor: OpenStruct.new(login: "viamin"),
            label: OpenStruct.new(name: "paid-build")
          )
        ])
      end

      it "returns execute_agent action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("execute_agent")
      end

      it "updates paid_state to in_progress" do
        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(issue.reload.paid_state).to eq("in_progress")
      end
    end

    context "when a trusted user added the label, then it was removed, and an untrusted user re-added it" do
      let(:issue) do
        create(:issue, project: project, labels: [ "paid-build" ], paid_state: "new",
               github_creator_login: "attacker")
      end

      before do
        allow(github_client).to receive(:issue_events).with(project.full_name, issue.github_number).and_return([
          OpenStruct.new(
            event: "labeled",
            created_at: Time.utc(2025, 1, 1, 10, 0),
            actor: OpenStruct.new(login: "viamin"),
            label: OpenStruct.new(name: "paid-build")
          ),
          OpenStruct.new(
            event: "unlabeled",
            created_at: Time.utc(2025, 1, 1, 11, 0),
            actor: OpenStruct.new(login: "viamin"),
            label: OpenStruct.new(name: "paid-build")
          ),
          OpenStruct.new(
            event: "labeled",
            created_at: Time.utc(2025, 1, 1, 12, 0),
            actor: OpenStruct.new(login: "attacker"),
            label: OpenStruct.new(name: "paid-build")
          )
        ])
      end

      it "returns none action because the last labeler is untrusted" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end

      it "does not change paid_state" do
        activity.execute(project_id: project.id, issue_id: issue.id)

        expect(issue.reload.paid_state).to eq("new")
      end
    end

    # Regression coverage for PR #1077: initial label-based sync of an open PR
    # carrying the automation label must NOT queue a default create_pr run.
    # The original bug queued create_pr on this exact payload; these tests pin
    # the decision boundary so re-introducing that code path fails loudly.
    describe "#1077 regression: initial sync of automation-labeled PRs" do
      let(:automation_project) do
        create(:project,
          label_mappings: {},
          automation_on_label_enabled: true,
          automation_label_name: "paid-automation")
      end

      it "returns no action for a paid-generated+paid-automation PR on initial sync (legacy path)" do
        pull_request = create(:issue, :pull_request,
          project: automation_project,
          labels: [ automation_project.generated_label_name, automation_project.automation_label_name ],
          paid_state: "completed",
          github_number: 77)

        result = activity.execute(project_id: automation_project.id, issue_id: pull_request.id)

        expect(result[:action]).to eq("none")
        expect(result[:decisions]).to eq([ { type: "noop" } ])
      end

      it "does not change paid_state for an existing automation-labeled PR on initial sync" do
        pull_request = create(:issue, :pull_request,
          project: automation_project,
          labels: [ automation_project.generated_label_name, automation_project.automation_label_name ],
          paid_state: "completed",
          github_number: 77)

        activity.execute(project_id: automation_project.id, issue_id: pull_request.id)

        expect(pull_request.reload.paid_state).to eq("completed")
      end

      it "returns noop for an automation-labeled PR without scan data" do
        pull_request = create(:issue, :pull_request,
          project: automation_project,
          labels: [ automation_project.automation_label_name ],
          paid_state: "new",
          github_number: 78)

        result = activity.execute(project_id: automation_project.id, issue_id: pull_request.id)

        expect(result[:action]).to eq("none")
        expect(result[:decisions]).to eq([ { type: "noop" } ])
      end

      it "still queues create_pr for automation-labeled issues (distinguishes from PRs)" do
        issue = create(:issue,
          project: automation_project,
          labels: [ automation_project.automation_label_name ],
          paid_state: "new",
          is_pull_request: false)
        allow(Automation::LabelPolicy).to receive(:trusted_user_added_label?)
          .with(automation_project, issue, automation_project.automation_label_name).and_return(true)

        result = activity.execute(project_id: automation_project.id, issue_id: issue.id)

        expect(result[:action]).to eq("execute_agent")
        expect(result[:decisions]).to eq([ { type: "queue_create_pr_run", issue_id: issue.id } ])
        expect(result).not_to have_key(:source_pull_request_number)
      end
    end

    context "when issue is from an untrusted user and an untrusted user added the label" do
      let(:issue) do
        create(:issue, project: project, labels: [ "paid-build" ], paid_state: "new",
               github_creator_login: "attacker")
      end

      before do
        allow(github_client).to receive(:issue_events).with(project.full_name, issue.github_number).and_return([
          OpenStruct.new(
            event: "labeled",
            actor: OpenStruct.new(login: "another-attacker"),
            label: OpenStruct.new(name: "paid-build")
          )
        ])
      end

      it "returns none action" do
        result = activity.execute(project_id: project.id, issue_id: issue.id)

        expect(result[:action]).to eq("none")
      end
    end
  end
end
