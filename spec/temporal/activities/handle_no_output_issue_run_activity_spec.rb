# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Activities::HandleNoOutputIssueRunActivity do
  around do |example|
    original_adapter = ProcessRunQueueJob.queue_adapter
    ProcessRunQueueJob.queue_adapter = ActiveJob::Base.queue_adapter
    example.run
  ensure
    ProcessRunQueueJob.queue_adapter = original_adapter
  end

  def issue_comment_failure_metadata(issue_state:, marker:, error: "comment rejected")
    {
      "issue_explanation_comment_failure" => {
        "issue_state" => issue_state,
        "marker" => marker,
        "error" => error,
        "recorded_at" => "2026-08-31T00:00:00Z"
      }
    }
  end

  def create_bot_project
    create(:project, :with_github_installation,
      label_mappings: { "build" => "paid-build", "needs_input" => "paid-needs-input" },
      automation_on_label_enabled: false)
  end

  def stub_bot_backed_agent_run(agent_run, project)
    allow(AgentRun).to receive(:find).with(agent_run.id).and_return(agent_run)
    allow(agent_run).to receive(:project).and_return(project)
    allow(project).to receive(:client).and_return(client)
  end

  let(:activity) { described_class.new }
  let(:project) do
    create(:project,
      label_mappings: { "build" => "paid-build", "needs_input" => "paid-needs-input" },
      automation_on_label_enabled: false)
  end
  let(:client) { instance_double(GithubClient) }
  let(:paid_bot_comment) do
    OpenStruct.new(body: "existing marker", user: OpenStruct.new(login: "paid-agents[bot]"))
  end

  before do
    allow(GithubClient).to receive(:new).and_return(client)
    allow(client).to receive(:add_comment)
    allow(client).to receive(:add_labels_to_issue)
    allow(client).to receive(:remove_label_from_issue)
    allow(client).to receive_messages(
      authenticated_login: nil,
      recent_issue_comments: [],
      remove_labels_from_issue: { removed: [], failed: [] }
    )
    allow(Projects::EnsureStandardLabels).to receive(:call_best_effort)
    allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
      { "disposition" => "recommend_close", "rationale" => "The issue is already resolved.", "next_action" => "Close the issue after reviewing the run evidence." }
    )
  end

  describe "#execute" do
    context "when output_present is false" do
      it "sets issue paid_state to failed" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(issue.reload.paid_state).to eq("failed")
      end

      it "marks agent run as failed" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(agent_run.reload.status).to eq("failed")
      end

      it "does not add the paid-needs-input label" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(client).not_to have_received(:add_labels_to_issue)
          .with(project.full_name, issue.github_number, [ "paid-needs-input" ])
      end

      it "does not post a needs-input comment on the issue" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(client).not_to have_received(:add_comment)
          .with(project.full_name, issue.github_number, a_string_including("Needs Input"))
      end

      it "does not include needs-input next-step instructions in a comment" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(client).not_to have_received(:add_comment)
          .with(project.full_name, issue.github_number,
            a_string_including("paid-needs-input").and(a_string_including("paid-build")))
      end

      it "logs the failure reason as infrastructure_error" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        log = agent_run.agent_run_logs.find_by(log_type: "system")
        expect(log.content).to include("infrastructure")
      end

      it "returns outcome infrastructure_error" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        result = activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(result[:outcome]).to eq("infrastructure_error")
      end

      it "classifies hidden provider quota output as provider_error" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)
        agent_run.log!("stderr", "Free model usage limit reached. Please try again later.")

        result = activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(result[:outcome]).to eq("provider_error")
        expect(agent_run.reload.status).to eq("failed")
        expect(issue.reload.paid_state).to eq("failed")
      end

      it "classifies hidden infrastructure output as infrastructure_error" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)
        agent_run.log!("stderr", "bwrap: No permissions to create a new namespace")

        result = activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(result[:outcome]).to eq("infrastructure_error")
        expect(agent_run.reload.status).to eq("failed")
        expect(issue.reload.paid_state).to eq("failed")
      end

      it "classifies hidden provider output from the most recent logs" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        5.times { |i| agent_run.log!("stdout", "progress line #{i}") }
        agent_run.log!("stderr", "Free model usage limit reached. Please try again later.")

        result = activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(result[:outcome]).to eq("provider_error")
        expect(agent_run.reload.status).to eq("failed")
      end

      it "enqueues ProcessRunQueueJob" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)
        expect { activity.execute(agent_run_id: agent_run.id, output_present: false) }
          .to have_enqueued_job(ProcessRunQueueJob)
      end
    end

    context "when output_present is true (recommend_close)" do
      # @spec NO-OUTPUT-ISSUE-001 NO-OUTPUT-ISSUE-009
      it "sets issue paid_state to recommend_close" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload.paid_state).to eq("recommend_close")
        expect(agent_run.reload.reconciliation.fetch("no_progress")).to include(
          "outcome" => "recommend_close",
          "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
          "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue)
        )
      end

      it "records the upstream outcome locally without mutating its issue" do # @spec UPSTREAM-ISSUE-004
        project.update!(
          pr_target: "upstream", upstream_full_name: "acme/widgets",
          auto_add_labels_enabled: false, inherit_priority_labels: false, auto_fix_merge_conflicts: false
        )
        issue = create(:issue, :in_progress, project: project, labels: [ "paid-build" ])
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload.paid_state).to eq("recommend_close")
        expect(client).not_to have_received(:add_comment)
        expect(client).not_to have_received(:add_labels_to_issue)
        expect(client).not_to have_received(:remove_label_from_issue)
        expect(client).not_to have_received(:remove_labels_from_issue)
      end

      it "posts a recommend-close comment on the issue" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).to have_received(:add_comment)
          .with(project.full_name, issue.github_number, a_string_including("Recommend Close"))
      end

      it "does not add the paid-needs-input label" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).not_to have_received(:add_labels_to_issue)
          .with(project.full_name, issue.github_number, [ "paid-needs-input" ])
      end

      it "adds the paid-recommend-close label so the issue surfaces for human review" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).to have_received(:add_labels_to_issue)
          .with(project.full_name, issue.github_number, [ "paid-recommend-close" ])
      end

      # @spec GH-LABELS-001
      it "syncs the standard label catalog before applying the recommend-close label" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(Projects::EnsureStandardLabels).to have_received(:call_best_effort).with(project: project, logger: anything)
      end

      it "uses the project-configured recommend_close label when set" do
        custom_project = create(:project,
          label_mappings: { "recommend_close" => "needs-review" },
          automation_on_label_enabled: false)
        issue = create(:issue, :in_progress, project: custom_project)
        agent_run = create(:agent_run, :running, project: custom_project, issue: issue,
          iterations: 3, cost_cents: 100)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).to have_received(:add_labels_to_issue)
          .with(custom_project.full_name, issue.github_number, [ "needs-review" ])
      end

      it "returns outcome recommend_close" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("recommend_close")
      end

      it "removes the needs-input label if present" do
        issue = create(:issue, :in_progress, project: project, labels: [ "paid-needs-input" ])
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).to have_received(:remove_label_from_issue)
          .with(project.full_name, issue.github_number, "paid-needs-input")
      end

      it "does not attempt to remove needs-input label when not present" do
        issue = create(:issue, :in_progress, project: project, labels: [])
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).not_to have_received(:remove_label_from_issue)
          .with(project.full_name, issue.github_number, "paid-needs-input")
      end

      # @spec NO-OUTPUT-ISSUE-001
      it "records a surfaced failure when recommend-close comment posting fails" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        allow(client).to receive(:add_comment).and_raise(GithubClient::Error, "comment rejected")

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload.paid_state).to eq("recommend_close")
        expect(agent_run.reload.error_message).to include("Recommend-close explanation comment could not be posted")
        expect(agent_run.external_metadata["issue_explanation_comment_failure"]).to include(
          "issue_state" => "recommend_close",
          "marker" => "<!-- paid:recommend-close -->",
          "error" => "comment rejected"
        )
      end
    end

    context "when observable output proposes remaining work" do
      let(:next_action) { "Approve the remaining Full LID implementation scope, then request continuation." }

      # @spec NO-OUTPUT-ISSUE-010
      it "parks the issue for the proposal's exact next action rather than recommending closure" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", "Phase 1 is approved; add the remaining LLD, EARS, tests, and implementation after approval.")
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "needs_input", "rationale" => "Implementation remains planned but was not performed.",
            "next_action" => next_action }
        )

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("needs_input")
        expect(issue.reload).to have_attributes(paid_state: "needs_input", needs_input_questions: [ next_action ])
        expect(agent_run.reload.reconciliation.fetch("no_output_disposition")).to include(
          "disposition" => "needs_input",
          "next_action" => next_action
        )
        expect(client).to have_received(:add_comment).with(project.full_name, issue.github_number,
          a_string_including(next_action))
        expect(client).not_to have_received(:add_comment).with(project.full_name, issue.github_number,
          a_string_including("Recommend Close"))
      end

      # @spec NO-OUTPUT-ISSUE-010
      it "preserves an already-authorized continuation without requesting human approval" do
        FeatureFlags.enable!(:automation_phases, project:)
        issue = create(:issue, :in_progress, project: project, labels: [ "paid-build" ])
        create(:work_item_continuation_grant, project:, issue:, start_phase: "coding", endpoint: "coding")
        agent_run = create(:agent_run, :running, project:, issue:, iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", "The implementation plan is ready; continue with the authorized coding work.")
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "continue", "rationale" => "The remaining work is within the existing grant.",
            "next_action" => "Continue with the planned implementation." }
        )

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("continue")
        expect(issue.reload).to have_attributes(paid_state: "in_progress", needs_input_questions: nil)
        expect(client).not_to have_received(:remove_labels_from_issue)
        expect(client).not_to have_received(:add_comment)
        expect(Llm::AssessNoOutputDisposition).to have_received(:call).with(
          agent_run:, diagnostic_output: kind_of(String), continuation_authorized: true
        )
      end

      # @spec NO-OUTPUT-ISSUE-009 NO-OUTPUT-ISSUE-010
      it "holds after two authorized automatic continuations make no delivery progress" do
        FeatureFlags.enable!(:automation_phases, project:)
        issue = create(:issue, :in_progress, project:, labels: [ "paid-build" ])
        create(:work_item_continuation_grant, project:, issue:, start_phase: "coding", endpoint: "coding")
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "continue", "rationale" => "The remaining work is within the existing grant.",
            "next_action" => "Continue with the planned implementation." }
        )

        2.times do
          agent_run = create(:agent_run, :running, :automatic, project:, issue:, goal: "create_pr",
            auto_pick: true, iterations: 3, cost_cents: 100)
          agent_run.log!("stdout", "Continue with the authorized coding work.")
          expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("continue")
        end

        expect(Issues::NoProgressCreatePrHold.diagnostic_for(issue)).to include(
          reason: "repeated_no_progress_create_pr"
        )
      end

      # @spec NO-OUTPUT-ISSUE-010
      it "fails closed to needs-input when the semantic disposition is malformed" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_raise(
          Llm::AssessNoOutputDisposition::DispositionFailure.new("invalid", category: "invalid_disposition")
        )

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("needs_input")
        expect(issue.reload.paid_state).to eq("needs_input")
        expect(client).not_to have_received(:add_labels_to_issue)
          .with(project.full_name, issue.github_number, [ "paid-recommend-close" ])
      end

      # @spec NO-OUTPUT-ISSUE-010
      it "reuses the persisted disposition on a repeated callback" do
        bot_project = create_bot_project
        issue = create(:issue, :in_progress, project: bot_project)
        agent_run = create(:agent_run, :running, project: bot_project, issue: issue,
          iterations: 3, cost_cents: 100)
        stub_bot_backed_agent_run(agent_run, bot_project)
        existing_comment = paid_bot_comment.dup
        existing_comment.body = "<!-- paid:needs-input -->\nExisting explanation"
        allow(client).to receive(:recent_issue_comments).and_return([], [ existing_comment ])
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "needs_input", "rationale" => "A decision is required.", "next_action" => "Choose the implementation scope." }
        )

        2.times { activity.execute(agent_run_id: agent_run.id, output_present: true) }

        expect(Llm::AssessNoOutputDisposition).to have_received(:call).once
        expect(client).to have_received(:add_comment).once
      end

      # @spec NO-OUTPUT-ISSUE-010
      it "rejects malformed persisted fields and replaces them with a fresh assessment" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100,
          reconciliation: { "no_output_disposition" => {
            "disposition" => "recommend_close", "rationale" => false, "next_action" => 42
          } })
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "needs_input", "rationale" => "A human decision is missing.",
            "next_action" => "Choose the supported implementation option." }
        )

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("needs_input")
        expect(Llm::AssessNoOutputDisposition).to have_received(:call).once
        expect(agent_run.reload.reconciliation.dig("no_output_disposition", "next_action"))
          .to eq("Choose the supported implementation option.")
      end

      # @spec NO-OUTPUT-ISSUE-012
      it "reassesses a persisted disposition after the issue intent changes" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project:, issue:, iterations: 3, cost_cents: 100,
          reconciliation: { "no_output_disposition" => {
            "disposition" => "needs_input", "rationale" => "Old question.", "next_action" => "Answer the old question."
          }, "no_output_disposition_revision" => Llm::AssessNoOutputDisposition.input_revision(
            issue:, diagnostic_output: ""
          ) })
        issue.update!(body: "Current delivery evidence identifies the completed work.")
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "delivered", "rationale" => "Current evidence identifies the delivery.",
            "next_action" => "Review current acceptance evidence." }
        )

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("delivered")
        expect(Llm::AssessNoOutputDisposition).to have_received(:call).once
        expect(issue.reload.paid_state).to eq("recommend_close")
      end

      # @spec NO-OUTPUT-ISSUE-012
      it "reuses a delivered disposition after its own label advances the GitHub revision" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project:, issue:, iterations: 3, cost_cents: 100)
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "delivered", "rationale" => "Current evidence identifies the delivery.",
            "next_action" => "Review current acceptance evidence." }
        )

        activity.execute(agent_run_id: agent_run.id, output_present: true)
        issue.update!(github_updated_at: 1.minute.from_now)
        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(Llm::AssessNoOutputDisposition).to have_received(:call).once
      end

      # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
      it "routes an upstream block to an actionable prerequisite without creating a clarifying question" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project:, issue:, iterations: 3, cost_cents: 100)
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "blocked", "rationale" => "The upstream fix is unreleased.",
            "next_action" => "Wait for the upstream release.", "blocker" => {
              "kind" => "external_prerequisite", "prerequisite" => "Temporal upstream fix #1234 is unreleased.",
              "release_condition" => "The upstream release containing #1234 is available."
            } }
        )

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("blocked")
        expect(issue.reload).to have_attributes(paid_state: "in_progress", paused: true, needs_input_questions: nil)
        expect(Notification.find_by!(source: "no_output_technical_block", subject: issue).metadata)
          .to include("release_condition" => "The upstream release containing #1234 is available.")
      end

      # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
      it "replaces a stale needs-input question with the technical prerequisite" do
        issue = create(:issue, :needs_input, project:, labels: [ "paid-needs-input" ],
          needs_input_questions: [ "What should Paid do next?" ])
        agent_run = create(:agent_run, :running, project:, issue:, iterations: 3, cost_cents: 100)
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "blocked", "rationale" => "The upstream fix is unreleased.",
            "next_action" => "Wait for the upstream release.", "blocker" => {
              "kind" => "external_prerequisite", "prerequisite" => "Temporal upstream fix #1234 is unreleased.",
              "release_condition" => "The upstream release containing #1234 is available."
            } }
        )

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload).to have_attributes(paid_state: "in_progress", paused: true, needs_input_questions: nil)
        expect(client).to have_received(:remove_label_from_issue)
          .with(project.full_name, issue.github_number, "paid-needs-input")
      end

      # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
      it "resolves a stale technical-block notification after reassessing the work as delivered" do
        issue = create(:issue, :in_progress, project:)
        agent_run = create(:agent_run, :running, project:, issue:, iterations: 3, cost_cents: 100)
        blocked = {
          "disposition" => "blocked", "rationale" => "The upstream fix is unreleased.",
          "next_action" => "Wait for the upstream release.", "blocker" => {
            "kind" => "external_prerequisite", "prerequisite" => "Temporal upstream fix #1234 is unreleased.",
            "release_condition" => "The upstream release containing #1234 is available."
          }
        }
        delivered = {
          "disposition" => "delivered", "rationale" => "The upstream fix is now delivered.",
          "next_action" => "Review current acceptance evidence."
        }
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(blocked, delivered)

        activity.execute(agent_run_id: agent_run.id, output_present: true)
        notification = Notification.find_by!(source: "no_output_technical_block", subject: issue)
        issue.update!(body: "The upstream release is now available.")
        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(notification.reload.resolved_at).to be_present
        expect(issue.reload).to have_attributes(paid_state: "in_progress", paused: true)
      end

      # @spec NO-OUTPUT-ISSUE-012
      it "does not clear a delivered-while-paused issue's existing pause" do
        issue = create(:issue, :in_progress, project: project, paused: true)
        agent_run = create(:agent_run, :running, project:, issue:, iterations: 3, cost_cents: 100)
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "delivered", "rationale" => "Current delivery evidence exists.",
            "next_action" => "Review current acceptance evidence." }
        )

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload).to have_attributes(paused: true, paid_state: "in_progress")
      end
    end

    context "when reconciling an earlier no-output disposition" do
      let(:reconciled_issue) { create(:issue, :in_progress, project:) }
      let(:reconciled_run) { create(:agent_run, :running, project:, issue: reconciled_issue, iterations: 3, cost_cents: 100) }
      let(:block_disposition) do
        { "disposition" => "blocked", "rationale" => "The upstream fix is unreleased.",
          "next_action" => "Wait for the upstream release.", "blocker" => {
            "kind" => "external_prerequisite", "prerequisite" => "Temporal upstream fix #1234 is unreleased.",
            "release_condition" => "The upstream release containing #1234 is available."
          } }
      end
      let(:technical_notice) do
        Notifications::Publish.call(account: project.account, source: "no_output_technical_block",
          subject: reconciled_issue, severity: :error, blocking: true,
          title: "Wait for the upstream fix", description: "The previous prerequisite is unresolved.")
      end

      [ [], [ "paid-needs-input" ] ].each do |labels|
        it "replaces stale questions with a technical block with labels #{labels.inspect}" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
          reconciled_run
          reconciled_issue.update!(paid_state: "needs_input", needs_input_questions: [ "Review the old run." ], labels:)
          allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(block_disposition)

          activity.execute(agent_run_id: reconciled_run.id, output_present: true)

          expect(reconciled_issue.reload).to have_attributes(paid_state: "in_progress", paused: true,
            needs_input_questions: nil, needs_input_since: nil)
          expect(client).to have_received(:remove_label_from_issue).with(project.full_name, reconciled_issue.github_number, "paid-needs-input") if labels.any?
        end
      end

      it "retries removal of the stale question label after a GitHub failure" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
        reconciled_run
        reconciled_issue.update!(paid_state: "needs_input", needs_input_questions: [ "Old question" ], labels: [ "paid-needs-input" ])
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(block_disposition)
        allow(client).to receive(:remove_label_from_issue).and_raise(GithubClient::Error, "temporarily unavailable")
        activity.execute(agent_run_id: reconciled_run.id, output_present: true)
        allow(client).to receive(:remove_label_from_issue).and_return(nil)

        activity.execute(agent_run_id: reconciled_run.id, output_present: true)

        expect(client).to have_received(:remove_label_from_issue).with(project.full_name, reconciled_issue.github_number, "paid-needs-input").twice
        expect(Llm::AssessNoOutputDisposition).to have_received(:call).once
        expect(Notification.where(source: "no_output_technical_block", subject: reconciled_issue, resolved_at: nil).count).to eq(1)
      end

      it "routes delivered stale questions to closure review without clearing the pause" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
        reconciled_run
        reconciled_issue.update!(paid_state: "needs_input", paused: true,
          needs_input_questions: [ "Review the old run." ], labels: [ "paid-needs-input", "paid-paused" ])
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "delivered", "rationale" => "Current delivery evidence exists.", "next_action" => "Review acceptance evidence." }
        )

        activity.execute(agent_run_id: reconciled_run.id, output_present: true)

        expect(reconciled_issue.reload).to have_attributes(paid_state: "recommend_close", paused: true, needs_input_questions: nil)
        expect(client).to have_received(:remove_label_from_issue).with(project.full_name, reconciled_issue.github_number, "paid-needs-input")
        expect(client).not_to have_received(:remove_label_from_issue).with(project.full_name, reconciled_issue.github_number, "paid-paused")
      end

      %w[delivered recommend_close].each do |disposition|
        it "resolves the old technical notice after reassessment as #{disposition}" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
          reconciled_run
          technical_notice
          reconciled_issue.update!(paused: true)
          other_notice = Notifications::Publish.call(account: project.account, source: "other_prerequisite",
            subject: reconciled_issue, severity: :error, blocking: true, title: "Keep this prerequisite", description: "Separate owner")
          allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
            { "disposition" => disposition, "rationale" => "Updated evidence replaces the previous blocker.", "next_action" => "Review current acceptance evidence." }
          )

          activity.execute(agent_run_id: reconciled_run.id, output_present: true)

          expect(technical_notice.reload.resolved_at).to be_present
          expect(other_notice.reload.resolved_at).to be_nil
          expect(reconciled_issue.reload.paused).to be(true)
        end
      end

      it "resolves the old technical notice for a newly assessed genuine question" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
        reconciled_run
        technical_notice
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "needs_input", "rationale" => "The prerequisite is met; an implementation choice remains.",
            "next_action" => "Choose SQLite or Postgres." }
        )

        activity.execute(agent_run_id: reconciled_run.id, output_present: true)

        expect(technical_notice.reload.resolved_at).to be_present
        expect(reconciled_issue.reload.needs_input_questions).to eq([ "Choose SQLite or Postgres." ])
      end

      it "retains the technical notice when semantic assessment is unavailable" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
        reconciled_run
        technical_notice
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_raise(
          Llm::AssessNoOutputDisposition::DispositionFailure.new("unavailable", category: "invalid_disposition")
        )

        2.times { activity.execute(agent_run_id: reconciled_run.id, output_present: true) }

        expect(technical_notice.reload.resolved_at).to be_nil
      end

      it "retries notification resolution after persisting a valid question assessment" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
        reconciled_run
        technical_notice
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "needs_input", "rationale" => "The prerequisite is met; a product choice remains.",
            "next_action" => "Choose SQLite or Postgres." }
        )
        allow(Notifications::Resolve).to receive(:call).and_raise(ActiveRecord::ConnectionTimeoutError, "try again")

        expect {
          activity.execute(agent_run_id: reconciled_run.id, output_present: true)
        }.to raise_error(ActiveRecord::ConnectionTimeoutError)
        allow(Notifications::Resolve).to receive(:call).and_call_original
        activity.execute(agent_run_id: reconciled_run.id, output_present: true)

        expect(technical_notice.reload.resolved_at).to be_present
        expect(Llm::AssessNoOutputDisposition).to have_received(:call).once
      end

      it "resolves the technical notice after an authorized continuation" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
        FeatureFlags.enable!(:automation_phases, project:)
        reconciled_run
        technical_notice
        create(:work_item_continuation_grant, project:, issue: reconciled_issue, start_phase: "coding", endpoint: "coding")
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "continue", "rationale" => "The prerequisite is met and coding is authorized.",
            "next_action" => "Continue the existing implementation." }
        )

        activity.execute(agent_run_id: reconciled_run.id, output_present: true)

        expect(technical_notice.reload.resolved_at).to be_present
        expect(Llm::AssessNoOutputDisposition).to have_received(:call).with(
          agent_run: kind_of(AgentRun), diagnostic_output: kind_of(String), continuation_authorized: true
        )
      end

      it "resolves the technical notice after a valid no-code-required completion" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
        technical_notice
        reconciled_run.log!("stdout", <<~TEXT)
          <!-- paid:no-code-required -->
          <!-- no-code-required-rationale-start -->
          The umbrella's required follow-up issues are already filed.
          <!-- no-code-required-rationale-end -->
        TEXT

        activity.execute(agent_run_id: reconciled_run.id, output_present: true)

        expect(reconciled_issue.reload.paid_state).to eq("completed")
        expect(technical_notice.reload.resolved_at).to be_present
      end

      it "retains the technical notice after a provider failure" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
        reconciled_run
        technical_notice

        activity.execute(agent_run_id: reconciled_run.id, output_present: false)

        expect(technical_notice.reload.resolved_at).to be_nil
      end

      %w[blocked delivered].each do |disposition|
        it "preserves a human-review hold recorded during #{disposition} assessment" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
          reconciled_run
          allow(Llm::AssessNoOutputDisposition).to receive(:call) do
            reconciled_issue.update!(paid_state: "manual_review", manual_review_reason: "Owner decision required",
              needs_input_questions: [ "Keep the owner decision." ], labels: [ "paid-hold-review", "paid-needs-input" ])
            disposition == "blocked" ? block_disposition : {
              "disposition" => "delivered", "rationale" => "Delivery evidence exists.", "next_action" => "Review acceptance evidence."
            }
          end

          activity.execute(agent_run_id: reconciled_run.id, output_present: true)

          expect(reconciled_issue.reload).to have_attributes(paid_state: "manual_review",
            manual_review_reason: "Owner decision required", needs_input_questions: [ "Keep the owner decision." ])
          expect(client).not_to have_received(:remove_label_from_issue)
        end
      end

      context "with an explicit human-review hold" do
        let(:hold) do
          { paid_state: "manual_review", manual_review_reason: "Owner decision required",
            needs_input_questions: [ "Keep the owner decision." ] }
        end

        it "preserves a hold recorded while question assessment is unavailable" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
          reconciled_run
          allow(Llm::AssessNoOutputDisposition).to receive(:call) do
            reconciled_issue.update!(hold)
            raise Llm::AssessNoOutputDisposition::DispositionFailure.new("unavailable", category: "invalid_disposition")
          end

          activity.execute(agent_run_id: reconciled_run.id, output_present: true)

          expect(reconciled_issue.reload).to have_attributes(hold)
          expect(client).not_to have_received(:add_comment)
        end

        it "preserves a hold recorded during a genuine-question assessment" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
          reconciled_run
          allow(Llm::AssessNoOutputDisposition).to receive(:call) do
            reconciled_issue.update!(hold)
            { "disposition" => "needs_input", "rationale" => "A product choice remains.",
              "next_action" => "Choose SQLite or Postgres." }
          end

          activity.execute(agent_run_id: reconciled_run.id, output_present: true)

          expect(reconciled_issue.reload).to have_attributes(hold)
          expect(client).not_to have_received(:add_comment)
        end

        {
          "provider" => "Error: quota exceeded (429).",
          "infrastructure" => "bwrap: no permissions to create a new namespace"
        }.each do |kind, output|
          it "preserves a human hold when the run has a #{kind} failure" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
            reconciled_run.log!("stdout", output)
            reconciled_issue.update!(hold)

            activity.execute(agent_run_id: reconciled_run.id, output_present: false)

            expect(reconciled_issue.reload).to have_attributes(hold)
            expect(reconciled_run.reload.status).to eq("failed")
          end
        end

        it "does not turn a no-code declaration into acceptance of a held decision" do # @spec NO-OUTPUT-ISSUE-012 OPERATOR-INBOX-030
          reconciled_run.log!("stdout", <<~TEXT)
            <!-- paid:no-code-required -->
            <!-- no-code-required-rationale-start -->
            The requested documentation is already present.
            <!-- no-code-required-rationale-end -->
          TEXT
          reconciled_issue.update!(hold)

          activity.execute(agent_run_id: reconciled_run.id, output_present: true)

          expect(reconciled_issue.reload).to have_attributes(hold)
          expect(reconciled_issue.no_code_required_at).to be_nil
          expect(client).not_to have_received(:add_comment)
        end
      end
    end

    context "when the agent declares a no-code-required completion" do
      let(:rationale) do
        "The umbrella's closeout scope is documentation and follow-up filing, already completed via #3557 and #3583."
      end
      let(:declaration) do
        <<~TEXT
          <!-- paid:no-code-required -->
          <!-- no-code-required-rationale-start -->
          #{rationale}
          <!-- no-code-required-rationale-end -->
        TEXT
      end

      # @spec NO-OUTPUT-ISSUE-003
      it "classifies the outcome as no_code_required, not recommend_close" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", declaration)

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("no_code_required")
      end

      # @spec NO-OUTPUT-ISSUE-003
      it "sets issue paid_state to completed instead of recommend_close" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", declaration)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload.paid_state).to eq("completed")
      end

      # @spec NO-OUTPUT-ISSUE-006
      it "stamps no_code_required_at so auto-pick's completed-issue recovery never re-picks it" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", declaration)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload.no_code_required_at).to be_present
      end

      # @spec NO-OUTPUT-ISSUE-003
      it "does not add the paid-recommend-close label" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", declaration)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).not_to have_received(:add_labels_to_issue)
          .with(project.full_name, issue.github_number, [ "paid-recommend-close" ])
      end

      # @spec NO-OUTPUT-ISSUE-003
      it "posts a comment surfacing the declared rationale for a human" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", declaration)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).to have_received(:add_comment)
          .with(project.full_name, issue.github_number, a_string_including(rationale))
      end

      # @spec NO-OUTPUT-ISSUE-003
      it "marks the agent run completed" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", declaration)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(agent_run.reload.status).to eq("completed")
      end

      # @spec NO-OUTPUT-ISSUE-003
      it "removes the needs-input label if present" do
        issue = create(:issue, :in_progress, project: project, labels: [ "paid-needs-input" ])
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", declaration)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).to have_received(:remove_label_from_issue)
          .with(project.full_name, issue.github_number, "paid-needs-input")
      end

      # @spec NO-OUTPUT-ISSUE-005
      it "detects the declaration when a verbose run logs past the comment-excerpt window" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        150.times { |i| agent_run.log!("stdout", "chatty progress line #{i}") }
        agent_run.log!("stdout", declaration)

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("no_code_required")
        expect(client).to have_received(:add_comment)
          .with(project.full_name, issue.github_number, a_string_including(rationale))
      end

      # @spec NO-OUTPUT-ISSUE-005
      it "detects the declaration when the run logs heavily after declaring" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", declaration)
        150.times { |i| agent_run.log!("stdout", "chatty follow-up line #{i}") }

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("no_code_required")
      end

      # @spec NO-OUTPUT-ISSUE-005
      it "detects the declaration on stderr even when stdout has ordinary progress output" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", "normal progress output, no declaration here")
        agent_run.log!("stderr", declaration)

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("no_code_required")
        expect(client).to have_received(:add_comment)
          .with(project.full_name, issue.github_number, a_string_including(rationale))
      end

      # @spec NO-OUTPUT-ISSUE-005
      it "ignores a declaration that has fallen out of the combined recent-log window" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stderr", declaration)
        (described_class::CLASSIFICATION_LOG_LIMIT + 1).times do |i|
          agent_run.log!("stdout", "newer stdout line #{i}")
        end

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("recommend_close")
      end

      # @spec NO-OUTPUT-ISSUE-003
      it "explains the omission when redaction empties the declared rationale" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", <<~TEXT)
          <!-- paid:no-code-required -->
          <!-- no-code-required-rationale-start -->
          The linked account needs to add more credits, so no code change applies.
          <!-- no-code-required-rationale-end -->
        TEXT

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).to have_received(:add_comment)
          .with(project.full_name, issue.github_number, a_string_including("rationale was withheld"))
      end

      # @spec NO-OUTPUT-ISSUE-004
      it "falls through to recommend_close when the marker has no rationale block" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", "<!-- paid:no-code-required -->\nNo rationale block here.")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("recommend_close")
        expect(issue.reload.paid_state).to eq("recommend_close")
      end

      # @spec NO-OUTPUT-ISSUE-004
      it "does not classify as no_code_required when the run produced no output" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", declaration)

        result = activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(result[:outcome]).to eq("infrastructure_error")
        expect(issue.reload.paid_state).to eq("failed")
        expect(agent_run.reload.status).to eq("failed")
      end

      # @spec NO-OUTPUT-ISSUE-004
      it "does not classify as no_code_required when the run did zero iterations" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 100)
        agent_run.log!("stdout", declaration)

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("infrastructure_error")
        expect(issue.reload.paid_state).to eq("failed")
        expect(agent_run.reload.status).to eq("failed")
      end

      # @spec NO-OUTPUT-ISSUE-008
      it "completes a zero-iteration main-agent run that declares no code is required" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 100)
        agent_run.record_runner_attempt("codex", success: true, output_chars: 250,
          execution_kind: AgentRun::MAIN_AGENT_EXECUTION_KIND)
        agent_run.log!("stdout", declaration)

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("no_code_required")
        expect(issue.reload.paid_state).to eq("completed")
      end
    end

    context "when classification resolves to needs_input" do
      before do
        allow(activity).to receive(:classify_outcome).and_return("needs_input")
      end

      # @spec GH-LABELS-001
      it "syncs the standard label catalog before applying the needs-input label" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(Projects::EnsureStandardLabels).to have_received(:call_best_effort).with(project: project, logger: anything)
      end

      # @spec NO-OUTPUT-ISSUE-001
      it "records a surfaced failure when needs-input comment posting fails" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)
        allow(client).to receive(:add_comment).and_raise(GithubClient::Error, "comment rejected")

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload.paid_state).to eq("needs_input")
        expect(agent_run.reload.error_message).to include("Needs-input explanation comment could not be posted")
        expect(agent_run.external_metadata["issue_explanation_comment_failure"]).to include(
          "issue_state" => "needs_input",
          "marker" => "<!-- paid:needs-input -->",
          "error" => "comment rejected"
        )
      end
    end

    context "when project uses automation label" do
      let(:auto_project) do
        create(:project,
          label_mappings: { "needs_input" => "paid-needs-input" },
          automation_on_label_enabled: true,
          automation_label_name: "my-auto")
      end

      it "does not post a needs-input comment for no-output failures" do
        issue = create(:issue, :in_progress, project: auto_project)
        agent_run = create(:agent_run, :running, project: auto_project, issue: issue)

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(client).not_to have_received(:add_comment)
          .with(auto_project.full_name, issue.github_number, a_string_including("my-auto"))
      end

      it "removes the automation trigger label for no-output failures" do
        issue = create(:issue, :in_progress, project: auto_project, labels: [ "my-auto" ])
        agent_run = create(:agent_run, :running, project: auto_project, issue: issue)

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(client).to have_received(:remove_labels_from_issue)
          .with(auto_project.full_name, issue.github_number, [ "my-auto" ])
      end

      it "keeps failed bookkeeping if trigger label removal fails" do
        issue = create(:issue, :in_progress, project: auto_project, labels: [ "my-auto" ])
        agent_run = create(:agent_run, :running, project: auto_project, issue: issue)
        allow(client).to receive(:remove_labels_from_issue).and_raise(GithubClient::Error, "API error")

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(agent_run.reload.status).to eq("failed")
        expect(issue.reload.paid_state).to eq("failed")
      end

      it "removes the automation trigger label on recommend_close in batch" do
        issue = create(:issue, :in_progress, project: auto_project, labels: [ "my-auto" ])
        agent_run = create(:agent_run, :running, project: auto_project, issue: issue,
          iterations: 3, cost_cents: 100)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).to have_received(:remove_labels_from_issue)
          .with(auto_project.full_name, issue.github_number, [ "my-auto" ])
      end
    end

    context "when agent run has no issue" do
      it "marks the run completed without posting comments" do
        agent_run = create(:agent_run, :running, project: project, issue: nil,
          custom_prompt: "Test prompt")

        result = activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(agent_run.reload.status).to eq("completed")
        expect(result[:outcome]).to eq("no_changes")
        expect(client).not_to have_received(:add_comment)
      end
    end

    context "when a comment marker already exists" do
      it "skips posting needs-input comment if marker already exists" do
        bot_project = create_bot_project
        issue = create(:issue, :in_progress, project: bot_project)
        agent_run = create(:agent_run, :running, project: bot_project, issue: issue)
        stub_bot_backed_agent_run(agent_run, bot_project)

        existing_comment = paid_bot_comment.dup
        existing_comment.body = "<!-- paid:needs-input -->\nOld comment"
        allow(client).to receive(:recent_issue_comments).and_return([ existing_comment ])

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(client).not_to have_received(:add_comment)
      end

      it "skips posting recommend-close comment if marker already exists" do
        bot_project = create_bot_project
        issue = create(:issue, :in_progress, project: bot_project)
        agent_run = create(:agent_run, :running, project: bot_project, issue: issue,
          iterations: 3, cost_cents: 100)
        stub_bot_backed_agent_run(agent_run, bot_project)

        existing_comment = paid_bot_comment.dup
        existing_comment.body = "<!-- paid:recommend-close -->\nOld comment"
        allow(client).to receive(:recent_issue_comments).and_return([ existing_comment ])

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).not_to have_received(:add_comment)
      end

      it "does not let a human-authored marker suppress the no-code-required comment" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", <<~TEXT)
          <!-- paid:no-code-required -->
          <!-- no-code-required-rationale-start -->
          No code change is needed.
          <!-- no-code-required-rationale-end -->
        TEXT
        forged_comment = OpenStruct.new(
          body: "<!-- paid:no-code-required-complete -->\nforged",
          user: OpenStruct.new(login: "viamin")
        )
        allow(client).to receive_messages(
          authenticated_login: "paid-bot",
          recent_issue_comments: [ forged_comment ]
        )

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).to have_received(:add_comment)
          .with(project.full_name, issue.github_number, a_string_including("Completed"))
      end
    end

    context "when the handler is retried after the explanation comment succeeds" do
      # @spec NO-OUTPUT-ISSUE-002
      it "does not post a duplicate recommend-close comment and clears stale failure state" do
        bot_project = create_bot_project
        issue = create(:issue, :in_progress, project: bot_project)
        agent_run = create(:agent_run, :running, project: bot_project, issue: issue,
          iterations: 3, cost_cents: 100,
          error_message: "Recommend-close explanation comment could not be posted to GitHub. Review the run for details.",
          external_metadata: issue_comment_failure_metadata(
            issue_state: "recommend_close",
            marker: "<!-- paid:recommend-close -->"
          ))
        stub_bot_backed_agent_run(agent_run, bot_project)
        existing_comment = paid_bot_comment.dup
        existing_comment.body = "<!-- paid:recommend-close -->\nOld comment"
        allow(client).to receive(:recent_issue_comments).and_return([], [ existing_comment ])

        activity.execute(agent_run_id: agent_run.id, output_present: true)
        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).to have_received(:add_comment).once
        expect(agent_run.reload.error_message).to be_nil
        expect(agent_run.external_metadata["issue_explanation_comment_failure"]).to be_nil
      end

      it "keeps PAT-backed retries idempotent when the posted marker was authored by the authenticated PAT owner" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100,
          error_message: "Recommend-close explanation comment could not be posted to GitHub. Review the run for details.",
          external_metadata: issue_comment_failure_metadata(
            issue_state: "recommend_close",
            marker: "<!-- paid:recommend-close -->"
          ))
        existing_comment = OpenStruct.new(
          body: "<!-- paid:recommend-close -->\nOld comment",
          user: OpenStruct.new(login: "paid-bot")
        )
        allow(client).to receive_messages(
          authenticated_login: "paid-bot",
          recent_issue_comments: [ existing_comment ]
        )

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).not_to have_received(:add_comment)
        expect(agent_run.reload.error_message).to be_nil
        expect(agent_run.external_metadata["issue_explanation_comment_failure"]).to be_nil
      end
    end

    context "when output is present but agent did not actually run (provider error)" do
      let(:credit_error) do
        "Error: This request requires more credits, or fewer max_tokens. " \
          "You requested up to 32000 tokens, but can only afford 4744. " \
          "To increase, visit https://openrouter.ai/settings/credits and add more credits"
      end

      it "classifies as provider_error when iterations and cost are zero" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", credit_error)

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("provider_error")
      end

      it "fails the run instead of completing it" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", credit_error)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(agent_run.reload.status).to eq("failed")
      end

      it "transitions issue to failed so it is retryable by auto-pick" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", credit_error)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload.paid_state).to eq("failed")
      end

      it "does not post a recommend-close comment on GitHub" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", credit_error)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).not_to have_received(:add_comment)
          .with(project.full_name, issue.github_number, a_string_including("Recommend Close"))
      end

      it "enqueues ProcessRunQueueJob for retry" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", credit_error)
        expect { activity.execute(agent_run_id: agent_run.id, output_present: true) }
          .to have_enqueued_job(ProcessRunQueueJob)
      end

      it "allows recommend_close when agent has iterations > 0" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 5, cost_cents: 0)
        agent_run.log!("stdout", "The issue is already fixed in the codebase")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("recommend_close")
      end

      it "classifies as infrastructure_error when iterations is zero even with cost > 0" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 50)
        agent_run.log!("stdout", "OK.")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("infrastructure_error")
        expect(issue.reload.paid_state).to eq("failed")
      end

      it "detects quota exceeded errors" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", "Error: quota exceeded for this API key")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("provider_error")
      end

      it "detects rate limit errors" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", "Error: rate limit exceeded, please retry later")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("provider_error")
      end

      it "detects free model usage limit wording as a provider error" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", "Free model usage limit reached. Please try again later.")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("provider_error")
      end

      it "detects provider errors from stderr even when stdout contains trivial output" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", "OK.")
        agent_run.log!("stderr", "Free model usage limit reached. Please try again later.")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("provider_error")
      end

      it "detects weekly limit wording as a provider error" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", "Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-05-18 11:22:32")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("provider_error")
      end

      it "detects DeepSeek insufficient balance wording as a provider error" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", "> build · deepseek-v4-pro\nError: Insufficient Balance")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("provider_error")
      end
    end

    context "when terminal diagnostics need attribution" do
      let(:issue) { create(:issue, :in_progress, project:) }
      let(:agent_run) do
        create(:agent_run, :running, project:, issue:, iterations: 0,
          runners_attempted: [ { "runner" => "codex", "success" => true,
                               "execution_kind" => "main_agent", "output_chars" => 200 } ])
      end
      let(:assessment) { { outcome: "not_terminal", reason: "Quoted source is not a runtime failure.", log_id: nil } }

      before do
        agent_run.log!("system", "Starting codex agent in container")
        allow(Llm::Request).to receive(:call) { OpenStruct.new(output: assessment.to_json, success?: true) }
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "does not fail successful work for the observed OpenCode source template" do
        agent_run.log!("stderr", '`permission requested: ${permission.permission} (${permission.patterns.join(", ")}); auto-rejecting`,')

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("recommend_close")
        expect(agent_run.reload.status).to eq("completed")
        expect(agent_run.reconciliation.dig("terminal_failure", "assessment", "outcome")).to eq("not_terminal")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "assesses a quoted disk-full fixture without treating it as a runtime failure" do
        agent_run.log!("stdout", 'expect(output).to include("ENOSPC: no space left on device")')

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("recommend_close")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "ignores a real failure from an earlier fallback attempt" do
        agent_run.log!("stderr", "ENOSPC: no space left on device, write")
        agent_run.log!("system", "Starting codex agent in container")
        agent_run.log!("stdout", "The new attempt finished its inspection.")

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("recommend_close")
        expect(Llm::Request).not_to have_received(:call)
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "preserves a confirmed current disk failure and names its evidence" do
        log = agent_run.agent_run_logs.create!(log_type: "stderr", content: "ENOSPC: no space left on device, write")
        assessment.replace(outcome: "disk_full", reason: "The current write failed.", log_id: log.id)

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("infrastructure_error")
        expect(agent_run.reload.error_message).to include("disk_full", log.id.to_s)
        expect(issue.reload.paid_state).to eq("failed")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "parks rather than completing when terminal attribution is unavailable" do
        agent_run.log!("stderr", "permission requested: external_directory (/tmp/*); auto-rejecting")
        allow(Llm::Request).to receive(:call).and_raise(AgentHarness::TimeoutError, "timeout")

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("needs_input")
        expect(issue.reload.needs_input_questions.join).to include("terminal failure")
      end

      # @spec NO-OUTPUT-ISSUE-013 NO-OUTPUT-ISSUE-012
      it "retains a technical notice when attribution fails after an older valid disposition" do
        agent_run.update!(reconciliation: { "no_output_disposition_source" => "assessment" })
        notice = Notifications::Publish.call(account: project.account, source: "no_output_technical_block",
          subject: issue, severity: :error, blocking: true, title: "Inspect the failure", description: "Evidence remains unresolved.")
        agent_run.log!("stderr", "ENOSPC: no space left on device")
        allow(Llm::Request).to receive(:call).and_raise(AgentHarness::TimeoutError, "timeout")

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(notice.reload.resolved_at).to be_nil
        expect(issue.reload.paid_state).to eq("needs_input")
      end

      # @spec NO-OUTPUT-ISSUE-013 CONTAINER-RUNTIME-092
      it "reserves uninspected workspace data when assessment cannot finish" do
        agent_run.update!(container_id: "owned-inspection-container")
        agent_run.log!("stderr", "ENOSPC: no space left on device")
        allow(Llm::Request).to receive(:call).and_raise(AgentHarness::TimeoutError, "timeout")

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(agent_run.reload.status).to eq("failed")
        expect(agent_run.workspace_only_retention?).to be(true)
        expect(agent_run.container_retained_until).to be > Time.current
        expect(agent_run.external_metadata.dig("failed_workspace_retention", "reason")).to eq("terminal_failure_inspection")
      end

      # @spec NO-OUTPUT-ISSUE-013 CONTAINER-RUNTIME-092
      it "preserves an existing shorter workspace deadline while parking" do
        expiry = 10.minutes.from_now
        agent_run.update!(container_id: "owned-inspection-container", container_retained_until: expiry)
        agent_run.log!("stderr", "ENOSPC: no space left on device")
        assessment.replace(outcome: "inconclusive", reason: "The result is not known.", log_id: nil)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(agent_run.reload.container_retained?).to be(true)
        expect(agent_run.container_retained_until).to be_within(1.second).of(expiry)
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "rejects a failure attributed to an unrelated log" do
        agent_run.log!("stderr", "ENOSPC: no space left on device")
        assessment.replace(outcome: "disk_full", reason: "A write failed.", log_id: -1)

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("needs_input")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "assesses quoted permission fixtures spread across log entries" do
        agent_run.log!("stderr", 'const template = "permission requested: ${n.permission}";')
        agent_run.log!("stdout", 'expect(error).to include("The user rejected permission to use this specific tool call")')

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("recommend_close")
        expect(Llm::Request).to have_received(:call).once
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "preserves a permission failure split across current-attempt log entries" do
        agent_run.log!("stderr", "permission requested: external_directory (/tmp/*)")
        log = agent_run.agent_run_logs.create!(log_type: "stdout", content: "Error: The user rejected permission to use this specific tool call.")
        assessment.replace(outcome: "permission_rejected", reason: "The current tool was rejected.", log_id: log.id)

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("infrastructure_error")
        expect(agent_run.reload.error_message).to include("permission_rejected", log.id.to_s)
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "reassesses changed evidence instead of reusing an earlier verdict" do
        agent_run.log!("stderr", '`permission requested: ${n.permission}; auto-rejecting`')
        activity.execute(agent_run_id: agent_run.id, output_present: true)
        log = agent_run.agent_run_logs.create!(log_type: "stderr", content: "ENOSPC: no space left on device")
        assessment.replace(outcome: "disk_full", reason: "A new current write failed.", log_id: log.id)

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("infrastructure_error")
        expect(Llm::Request).to have_received(:call).twice
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "retires an unavailable verdict when a new attempt has clean evidence" do
        agent_run.log!("stderr", "ENOSPC: no space left on device")
        allow(Llm::Request).to receive(:call).and_raise(AgentHarness::TimeoutError, "timeout")
        activity.execute(agent_run_id: agent_run.id, output_present: true)
        agent_run.log!("system", "Starting codex agent in container")
        allow(Llm::AssessNoOutputDisposition).to receive(:call).and_return(
          { "disposition" => "needs_input", "rationale" => "Product choice required.", "next_action" => "Choose the supported platform." }
        )

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload.needs_input_questions).to eq([ "Choose the supported platform." ])
        expect(agent_run.reload.reconciliation.dig("terminal_failure", "source")).to eq("superseded")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "keeps the diagnostic location when a log has a long unrelated prefix" do
        log = agent_run.agent_run_logs.create!(log_type: "stderr", content: "ordinary output " * 400 + "ENOSPC: no space left on device")
        assessment.replace(outcome: "disk_full", reason: "A current write failed.", log_id: log.id)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(Llm::Request).to have_received(:call).with(hash_including(prompt: a_string_including("ENOSPC: no space left on device")))
        expect(agent_run.reload.status).to eq("failed")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "parks inconclusive attribution without clearing a technical notice" do
        agent_run.update!(reconciliation: { "no_output_disposition_source" => "assessment" })
        notice = Notifications::Publish.call(account: project.account, source: "no_output_technical_block",
          subject: issue, severity: :error, blocking: true, title: "Inspect the failure", description: "Evidence remains unresolved.")
        agent_run.log!("stderr", "ENOSPC: no space left on device")
        assessment.replace(outcome: "inconclusive", reason: "The write's final outcome is unclear.", log_id: nil)

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("needs_input")
        expect(notice.reload.resolved_at).to be_nil
        expect(agent_run.reload.reconciliation.dig("terminal_failure", "assessment", "outcome")).to eq("inconclusive")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "parks when candidate volume exceeds the assessment budget instead of dropping evidence" do
        21.times { |index| agent_run.log!("stderr", "fixture #{index}: no space left on device") }

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("needs_input")
        expect(Llm::Request).not_to have_received(:call)
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "does not apply a verdict after its diagnostic evidence changes" do
        agent_run.log!("stderr", '`permission requested: ${n.permission}; auto-rejecting`')
        allow(Llm::Request).to receive(:call) do
          agent_run.log!("stderr", "ENOSPC: no space left on device, write")
          OpenStruct.new(output: assessment.to_json, success?: true)
        end

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("needs_input")
        expect(issue.reload.paid_state).to eq("needs_input")
        expect(agent_run.reload.reconciliation.dig("terminal_failure", "source")).to eq("unavailable")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "does not mutate a newer execution when attribution returns late" do
        agent_run.log!("stderr", '`permission requested: ${n.permission}; auto-rejecting`')
        allow(Llm::Request).to receive(:call) do
          agent_run.update!(started_at: agent_run.started_at + 1.second)
          agent_run.log!("system", "Starting codex agent in container")
          OpenStruct.new(output: assessment.to_json, success?: true)
        end

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)).to include(skipped: true)
        expect(agent_run.reload.status).to eq("running")
        expect(issue.reload.paid_state).to eq("in_progress")
        expect(client).not_to have_received(:add_comment)
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "distinguishes cancellation of the same execution from replacement" do
        agent_run.log!("stderr", "ENOSPC: no space left on device")
        allow(Llm::Request).to receive(:call) do
          agent_run.update!(status: "cancelled")
          OpenStruct.new(output: assessment.to_json, success?: true)
        end

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)).to include(skipped: true, outcome: "run_state_changed")
        expect(agent_run.reload.status).to eq("cancelled")
        expect(client).not_to have_received(:add_comment)
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "propagates SDK cancellation instead of parking the issue" do
        agent_run.log!("stderr", "ENOSPC: no space left on device")
        allow(Llm::Request).to receive(:call).and_raise(Temporalio::Error::CanceledError, "cancelled")

        expect { activity.execute(agent_run_id: agent_run.id, output_present: true) }.to raise_error(Temporalio::Error::CanceledError)
        expect(agent_run.reload.status).to eq("running")
        expect(issue.reload.paid_state).to eq("in_progress")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "points to credential recovery when the assessor cannot authenticate" do
        agent_run.log!("stderr", "ENOSPC: no space left on device")
        allow(Llm::Request).to receive(:call).and_raise(AgentHarness::AuthenticationError, "private-provider-detail")

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload.needs_input_questions.join).to include("Reconnect")
        expect(agent_run.reload.reconciliation.dig("terminal_failure", "reason")).to eq("authentication_unavailable")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "checks the snapshot again after the subsequent disposition assessment" do
        agent_run.log!("stderr", '`permission requested: ${n.permission}; auto-rejecting`')
        allow(Llm::AssessNoOutputDisposition).to receive(:call) do
          agent_run.log!("stderr", "ENOSPC: no space left on device")
          { "disposition" => "recommend_close", "rationale" => "Already fixed.", "next_action" => "Close after review." }
        end

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("needs_input")
        expect(issue.reload.paid_state).to eq("needs_input")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "includes split permission signals buried inside a long log entry" do
        agent_run.log!("stderr", "prefix " * 5000 + "permission requested: external_directory (/project-special/*)" + " suffix" * 5000)
        log = agent_run.agent_run_logs.create!(log_type: "stdout", content: "The user rejected permission to use this specific tool call.")
        assessment.replace(outcome: "permission_rejected", reason: "The current tool was rejected.", log_id: log.id)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(Llm::Request).to have_received(:call).with(hash_including(prompt: a_string_including("/project-special/*")))
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "parks when a single candidate cannot fit all of its matching evidence" do
        agent_run.log!("stderr", ("unrelated output " * 20 + "no space left on device\n") * 21)

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)[:outcome]).to eq("needs_input")
        expect(Llm::Request).not_to have_received(:call)
        expect(agent_run.reload.reconciliation.dig("terminal_failure", "reason")).to eq("evidence_budget_exceeded")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "retains matching evidence of different kinds in the same long log" do
        text = '`permission requested: ${n.permission}; auto-rejecting`' + " middle" * 5000 +
          "customer.db: no space left on device" + " suffix" * 5000
        log = agent_run.agent_run_logs.create!(log_type: "stderr", content: text)
        assessment.replace(outcome: "disk_full", reason: "The current database write failed.", log_id: log.id)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(Llm::Request).to have_received(:call).with(hash_including(prompt: a_string_including("customer.db: no space left on device")))
        expect(agent_run.reload.status).to eq("failed")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "preserves the first completed callback when another verdict returns late" do
        log = agent_run.agent_run_logs.create!(log_type: "stderr", content: "ENOSPC: no space left on device")
        requests = 0
        allow(Llm::Request).to receive(:call) do
          requests += 1
          if requests == 1
            activity.execute(agent_run_id: agent_run.id, output_present: true)
            OpenStruct.new(output: assessment.to_json, success?: true)
          else
            OpenStruct.new(output: { outcome: "disk_full", reason: "The current write failed.", log_id: log.id }.to_json, success?: true)
          end
        end

        expect(activity.execute(agent_run_id: agent_run.id, output_present: true)).to include(skipped: true)
        expect(agent_run.reload.status).to eq("failed")
        expect(agent_run.reconciliation.dig("terminal_failure", "assessment", "outcome")).to eq("disk_full")
      end

      # @spec NO-OUTPUT-ISSUE-013
      it "reuses an assessment for identical evidence on activity retries" do
        agent_run.log!("stderr", '`permission requested: ${n.permission}; auto-rejecting`')
        2.times { activity.execute(agent_run_id: agent_run.id, output_present: true) }

        expect(Llm::Request).to have_received(:call).once
      end
    end

    context "when output is present but agent hit infrastructure errors" do
      let(:bwrap_error) do
        "I'm blocked by the local execution environment. " \
          "bwrap: No permissions to create a new namespace, likely because " \
          "the kernel does not allow non-privileged user namespaces."
      end

      it "classifies as infrastructure_error when iterations and cost are zero" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", bwrap_error)

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("infrastructure_error")
      end

      it "fails the run instead of completing it" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", bwrap_error)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(agent_run.reload.status).to eq("failed")
      end

      it "transitions issue to failed so it is retryable by auto-pick" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", bwrap_error)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload.paid_state).to eq("failed")
      end

      it "detects sandbox error variants" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", "sandbox error: cannot create namespace")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("infrastructure_error")
      end

      it "treats no-space-left runtime failures as infrastructure errors even after some work" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 22)
        agent_run.log!("stdout", <<~LOG)
          error https://registry.yarnpkg.com/@esbuild/openbsd-x64/-/openbsd-x64-0.28.0.tgz:
          Extracting tar content of undefined failed, the file appears to be corrupt:
          "ENOSPC: no space left on device, write"
        LOG

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("infrastructure_error")
        expect(agent_run.reload.status).to eq("failed")
        expect(issue.reload.paid_state).to eq("failed")
      end

      it "treats permission auto-rejects as infrastructure errors even after some work" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 22)
        agent_run.log!("stderr", "! permission requested: external_directory (/home/agent/.cache/yarn/*); auto-rejecting")
        agent_run.log!("stdout", "Error: The user rejected permission to use this specific tool call.")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("infrastructure_error")
        expect(agent_run.reload.status).to eq("failed")
        expect(issue.reload.paid_state).to eq("failed")
      end

      it "does not treat a bare tool-permission rejection quote as infrastructure error" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", <<~LOG)
          I found the prior failure note: "The user rejected permission to use this specific tool call."
          That appears to be from an earlier run and is not needed for this issue.
        LOG

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("recommend_close")
      end

      it "allows recommend_close when agent has iterations > 0 despite bwrap mention" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", "Checked the code and bwrap config looks fine")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("recommend_close")
      end

      it "detects opencode ProviderModelNotFoundError as infrastructure error" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", "Error: Model not found: glm-5.1/.\nProviderModelNotFoundError: ProviderModelNotFoundError")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("infrastructure_error")
      end

      it "transitions misconfigured opencode runs to failed for auto-pick retry" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", "Error: Model not found: glm-5.1/.")

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(issue.reload.paid_state).to eq("failed")
        expect(agent_run.reload.status).to eq("failed")
      end

      it "does not match a bare 'model not found' phrase quoted in agent output" do
        # The colon in /Model not found:/ guards against false-positives on
        # natural-language mentions of the phrase that the agent might quote
        # back from issue bodies or web fetches. With zero iterations and
        # zero cost the agent did no real work, so the correct fallback is
        # infrastructure_error (not recommend_close).
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", "The user reported a model not found bug last week")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("infrastructure_error")
      end

      it "classifies trivial output with zero iterations and zero cost as infrastructure_error" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, cost_cents: 0)
        agent_run.log!("stdout", "OK.")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("infrastructure_error")
        expect(issue.reload.paid_state).to eq("failed")
      end

      # @spec NO-OUTPUT-ISSUE-008
      it "classifies smoke-only turn data as infrastructure_error" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 0, turns_completed: 1, streaming_turns_data: [ { "turn_number" => 1 } ])
        agent_run.log!("stdout", "Smoke preflight completed")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("infrastructure_error")
      end

      # @spec NO-OUTPUT-ISSUE-008
      it "classifies a provider failure as provider_error despite zero iterations" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue, iterations: 0)
        agent_run.record_runner_attempt("codex", success: false, error_type: "rate_limited")
        agent_run.log!("stderr", "Error: quota exceeded")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("provider_error")
      end

      # @spec NO-OUTPUT-ISSUE-008
      it "recommends close after successful main-agent work despite zero iterations" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue, iterations: 0)
        agent_run.record_runner_attempt("codex", success: true, output_chars: 250,
          execution_kind: AgentRun::MAIN_AGENT_EXECUTION_KIND)
        agent_run.log!("stdout", "Inspected the implementation; no further code changes are needed.")

        result = activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(result[:outcome]).to eq("recommend_close")
      end
    end

    context "when an issue cycles through outcomes (label hygiene)" do
      it "does not touch recommend-close labels for no-output failures" do
        issue = create(:issue, :in_progress, project: project,
          labels: [ "paid-build", "paid-recommend-close" ])
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(client).not_to have_received(:remove_label_from_issue)
          .with(project.full_name, issue.github_number, "paid-recommend-close")
      end

      it "skips remove_label_from_issue for paid-recommend-close when not present" do
        issue = create(:issue, :in_progress, project: project, labels: [ "paid-build" ])
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(client).not_to have_received(:remove_label_from_issue)
          .with(project.full_name, issue.github_number, "paid-recommend-close")
      end

      it "is re-applied (idempotent) when a re-run produces the same recommend_close outcome" do
        issue = create(:issue, :in_progress, project: project,
          labels: [ "paid-build", "paid-recommend-close" ])
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        # Same label is re-added; GitHub's add_labels_to_issue is idempotent.
        expect(client).to have_received(:add_labels_to_issue)
          .with(project.full_name, issue.github_number, [ "paid-recommend-close" ])
      end
    end

    context "when GitHub comment would contain provider error text" do
      it "redacts provider error lines from recommend_close comments" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          iterations: 3, cost_cents: 100)
        agent_run.log!("stdout", "Some legitimate output\nError: quota exceeded\nMore output")

        activity.execute(agent_run_id: agent_run.id, output_present: true)

        expect(client).to have_received(:add_comment) do |_repo, _number, body|
          expect(body).to include("Recommend Close")
          expect(body).not_to include("quota exceeded")
        end
      end

      it "does not post needs-input comments for no-output failures" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)
        agent_run.log!("stderr", "Some context\nrequires more credits\nMore context")

        result = activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(result[:outcome]).to eq("infrastructure_error")
        expect(client).not_to have_received(:add_comment)
      end
    end

    context "when GitHub API returns errors" do
      it "fails the run without posting a needs-input comment" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        allow(client).to receive(:add_comment).and_raise(GithubClient::Error, "API error")

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(client).not_to have_received(:add_comment)
        expect(agent_run.reload.status).to eq("failed")
        expect(issue.reload.paid_state).to eq("failed")
      end

      it "fails the run without adding a needs-input label" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue)

        allow(client).to receive(:add_labels_to_issue).and_raise(GithubClient::Error, "API error")

        activity.execute(agent_run_id: agent_run.id, output_present: false)

        expect(client).not_to have_received(:add_labels_to_issue)
        expect(agent_run.reload.status).to eq("failed")
      end
    end
  end
end
