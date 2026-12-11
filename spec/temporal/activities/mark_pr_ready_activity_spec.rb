# frozen_string_literal: true

require "rails_helper"

RSpec.describe Activities::MarkPrReadyActivity do
  let(:activity) { described_class.new }
  let(:project) { create(:project) }
  let(:issue) do
    create(:issue, :pull_request,
      project: project,
      github_number: 42,
      pr_review_phase: "draft")
  end
  let(:github_client) { instance_double(GithubClient) }
  let(:head_sha) { "a" * 40 }

  before do
    allow(pr_data).to receive(:head).and_return(Struct.new(:sha).new(head_sha))
    allow(GithubClient).to receive(:new).and_return(github_client)
    allow(Projects::EnsureStandardLabels).to receive(:call_best_effort)
  end

  describe "#execute" do
    context "when PR is draft and mutation succeeds" do
      let(:pr_data) { double("pr_data", draft: true) } # rubocop:disable RSpec/VerifiedDoubles

      before do
        allow(github_client).to receive(:pull_request)
          .with(project.full_name, 42)
          .and_return(pr_data)
        allow(github_client).to receive(:mark_pull_request_ready)
          .and_return({ "id" => "PR_123", "isDraft" => false })
        allow(github_client).to receive(:add_labels_to_issue)
      end

      it "marks the PR as ready on GitHub" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(github_client).to have_received(:mark_pull_request_ready)
          .with(project.full_name, 42)
      end

      it "updates issue pr_review_phase to ready" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("ready")
      end

      # @spec PR-ESCALATION-033
      it "records the ready head and keeps its original observation on retry" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)
        observed_at = issue.reload.pr_ready_cycle_started_at
        expect(observed_at).to be_present
        expect(issue.pr_ready_cycle_head_sha).to eq(head_sha)

        travel 1.minute do
          activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)
        end
        expect(issue.reload.pr_ready_cycle_started_at).to eq(observed_at)
      end

      # @spec PR-ESCALATION-033
      it "preserves an escalation that predates the activity without changing GitHub" do
        issue.update!(pr_review_phase: "escalated")

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:marked_ready]).to be(false)
        expect(issue.reload.pr_review_phase).to eq("escalated")
        expect(github_client).not_to have_received(:mark_pull_request_ready)
        expect(github_client).not_to have_received(:add_labels_to_issue)
      end

      # @spec PR-ESCALATION-033
      it "preserves an escalation recorded during the provider mutation" do
        allow(github_client).to receive(:mark_pull_request_ready) do
          Issue.find(issue.id).update!(pr_review_phase: "escalated")
          { "isDraft" => false }
        end

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:marked_ready]).to be(false)
        expect(issue.reload.pr_review_phase).to eq("escalated")
        expect(github_client).not_to have_received(:add_labels_to_issue)
      end

      # @spec AUTOMATION-PHASES-008
      it "completes a coding grant so reopening the PR does not restore authorization" do
        FeatureFlags.enable!(:automation_phases, project:)
        project.update!(automation_phase_settings: {
          "phases" => { "coding" => false }, "release" => false, "deployment" => false
        })
        grant = create(:work_item_continuation_grant, project:, issue:, start_phase: "coding", endpoint: "coding")

        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)
        issue.update!(pr_review_phase: "restarted")

        decision = Automation::EffectivePolicy.call(project:, phase: "coding", work_item: issue, trigger: :automatic)
        expect(grant.reload).to be_completed
        expect(decision).not_to be_permitted
      end

      it "adds the paid-ready label" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(github_client).to have_received(:add_labels_to_issue)
          .with(project.full_name, 42, [ "paid-ready" ])
      end

      # @spec GH-LABELS-001
      it "syncs the standard label catalog before applying the label" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(Projects::EnsureStandardLabels).to have_received(:call_best_effort).with(project: project, logger: anything)
      end

      it "returns marked_ready: true" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:marked_ready]).to be true
      end
    end

    context "when PR is draft but mutation reports still draft" do
      let(:pr_data) { double("pr_data", draft: true) } # rubocop:disable RSpec/VerifiedDoubles

      before do
        allow(github_client).to receive(:pull_request)
          .with(project.full_name, 42)
          .and_return(pr_data)
        allow(github_client).to receive(:mark_pull_request_ready)
          .and_return({ "id" => "PR_123", "isDraft" => true })
      end

      it "returns marked_ready: false" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:marked_ready]).to be false
      end

      it "does not update issue phase" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("draft")
      end
    end

    context "when mutation response is missing isDraft key" do
      let(:pr_data) { double("pr_data", draft: true) } # rubocop:disable RSpec/VerifiedDoubles

      before do
        allow(github_client).to receive(:pull_request)
          .with(project.full_name, 42)
          .and_return(pr_data)
        allow(github_client).to receive(:mark_pull_request_ready)
          .and_return({ "id" => "PR_123" })
      end

      it "returns marked_ready: false" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:marked_ready]).to be false
      end

      it "does not update issue phase" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("draft")
      end
    end

    context "when label addition fails" do
      let(:pr_data) { double("pr_data", draft: true) } # rubocop:disable RSpec/VerifiedDoubles

      before do
        allow(github_client).to receive(:pull_request)
          .with(project.full_name, 42)
          .and_return(pr_data)
        allow(github_client).to receive(:mark_pull_request_ready)
          .and_return({ "id" => "PR_123", "isDraft" => false })
        allow(github_client).to receive(:add_labels_to_issue)
          .and_raise(GithubClient::Error, "Not found")
      end

      it "still returns marked_ready: true" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:marked_ready]).to be true
      end

      it "still updates the phase to ready" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("ready")
      end
    end

    context "when PR is already non-draft" do
      let(:pr_data) { double("pr_data", draft: false) } # rubocop:disable RSpec/VerifiedDoubles

      before do
        allow(github_client).to receive(:pull_request)
          .with(project.full_name, 42)
          .and_return(pr_data)
        allow(github_client).to receive(:mark_pull_request_ready)
        allow(github_client).to receive(:add_labels_to_issue)
      end

      it "skips the GitHub API call" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(github_client).not_to have_received(:mark_pull_request_ready)
      end

      it "updates issue phase to ready" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("ready")
      end
    end
  end
end
