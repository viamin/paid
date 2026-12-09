# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Activities::ScanPaidPrsActivity do
  describe "#maybe_restart_draft label cleanup" do
    let(:activity) { described_class.new }
    let(:github_client) { instance_double(GithubClient) }
    let(:project) { create(:project) }
    let(:head_sha) { "a" * 40 }
    let(:pr_data) { OpenStruct.new(draft: true, head: OpenStruct.new(sha: head_sha)) }
    let(:timeline_provider) { instance_double(Automation::Providers::WorkItemProvider) }
    let(:repository_provider) { instance_double(Automation::Providers::RepositoryProvider) }
    let(:provider_context) do
      instance_double(Automation::Signals::ProviderContext,
        project: project,
        repo: project.full_name,
        repository_provider: repository_provider,
        work_item_provider: timeline_provider)
    end
    let(:draft_transition) do
      Automation::Providers::Data::TimelineEvent.new(
        event: :converted_to_draft,
        actor_login: "owner",
        label_name: nil,
        created_at: Time.current,
        raw: {}
      )
    end

    def observe_issue_lock
      state = { held: false }
      allow(issue).to receive(:with_lock).and_wrap_original do |method, *args, &block|
        method.call(*args) do
          state[:held] = true
          begin
            block.call
          ensure
            state[:held] = false
          end
        end
      end
      state
    end

    before do
      allow(project).to receive(:client).and_return(github_client)
      allow(repository_provider).to receive(:remove_label)
      allow(Automation::Signals::ProviderContext).to receive(:for).and_return(provider_context)
      allow(timeline_provider).to receive(:fetch_issue_timeline).and_return([ draft_transition ])
      # invalidate_pr_progress_state clears derived caches that are irrelevant
      # here and require extra setup; the restart transition is the subject.
      allow(activity).to receive(:invalidate_pr_progress_state)
    end

    context "when the PR carries the paid-escalated label" do
      let(:issue) do
        create(:issue, :pull_request,
          project: project,
          github_number: 42,
          pr_review_phase: "escalated",
          pr_escalation_started_at: 1.minute.ago,
          pr_escalation_head_sha: head_sha,
          labels: [ "paid-generated", described_class::PAID_ESCALATED_LABEL ])
      end

      before { project.update!(allowed_github_usernames: [ "owner" ]) }

      # @spec PR-ESCALATION-033
      it "rejects a missing cycle head before retrieving provider history" do
        issue.update!(pr_escalation_head_sha: nil)

        expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(false)

        expect(timeline_provider).not_to have_received(:fetch_issue_timeline)
        expect(issue.reload.pr_review_phase).to eq("escalated")
      end

      # @spec PR-ESCALATION-033
      it "rejects a changed head before retrieving provider history" do
        issue.update!(pr_escalation_head_sha: "b" * 40)

        expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(false)

        expect(timeline_provider).not_to have_received(:fetch_issue_timeline)
        expect(issue.reload.pr_review_phase).to eq("escalated")
      end

      it "restarts the phase" do
        activity.send(:maybe_restart_draft, project, issue, pr_data)

        expect(issue.reload.pr_review_phase).to eq("restarted")
      end

      it "strips the label from the local labels array" do
        activity.send(:maybe_restart_draft, project, issue, pr_data)

        expect(issue.reload.labels).not_to include(described_class::PAID_ESCALATED_LABEL)
      end

      it "removes the label on GitHub" do
        activity.send(:maybe_restart_draft, project, issue, pr_data)

        expect(repository_provider).to have_received(:remove_label)
          .with(repo: project.full_name, number: 42, label: described_class::PAID_ESCALATED_LABEL)
      end

      it "does not abort the restart when host label removal fails" do
        allow(repository_provider).to receive(:remove_label)
          .and_raise(Automation::Providers::RepositoryProvider::ProviderError, "boom")

        expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(true)
        expect(issue.reload.pr_review_phase).to eq("restarted")
      end

      # @spec PR-ESCALATION-033
      it "preserves every escalation reason and token allowance without a new owner transition" do
        Issue::PR_ESCALATION_REASONS.each do |reason|
          issue.update!(
            pr_review_phase: "escalated",
            pr_escalation_reason: reason,
            draft_review_count: 3,
            review_goal_retry_count: 2,
            pr_auto_continue_token_limit_override_usage: 12,
            pr_auto_continue_token_limit_override_allowance: 8
          )
          allow(timeline_provider).to receive(:fetch_issue_timeline).and_return([])

          2.times do
            expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(false)
          end

          issue.reload
          expect(issue).to have_attributes(pr_review_phase: "escalated", pr_escalation_reason: reason,
            draft_review_count: 3, review_goal_retry_count: 2,
            pr_auto_continue_token_limit_override_usage: 12, pr_auto_continue_token_limit_override_allowance: 8)
        end
      end

      # @spec PR-ESCALATION-033
      it "rejects untrusted, old-cycle, and stale-head draft transitions" do
        [
          draft_transition.with(actor_login: "outsider"),
          draft_transition.with(created_at: 2.minutes.ago),
          draft_transition
        ].each_with_index do |event, index|
          issue.update!(pr_review_phase: "escalated", labels: [ described_class::PAID_ESCALATED_LABEL ])
          allow(timeline_provider).to receive(:fetch_issue_timeline).and_return([ event ])
          current_pr_data = index == 2 ? OpenStruct.new(draft: true, head: OpenStruct.new(sha: "b" * 40)) : pr_data

          expect(activity.send(:maybe_restart_draft, project, issue, current_pr_data)).to be(false)
          expect(issue.reload.pr_review_phase).to eq("escalated")
        end
      end

      # @spec PR-ESCALATION-033
      it "fails closed when transition history is unavailable and is idempotent after a valid restart" do
        allow(timeline_provider).to receive(:fetch_issue_timeline)
          .and_raise(Automation::Providers::WorkItemProvider::ProviderError, "unavailable")

        expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(false)
        expect(issue.reload.pr_review_phase).to eq("escalated")

        allow(timeline_provider).to receive(:fetch_issue_timeline).and_return([ draft_transition ])
        expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(true)
        expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(false)
      end

      # @spec PR-ESCALATION-033
      it "preserves ignored-mode escalations for the local unblock action" do
        project.update!(label_integration_mode: "ignored")

        expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(false)
        expect(issue.reload.pr_review_phase).to eq("escalated")
        expect(repository_provider).not_to have_received(:remove_label)
      end

      # @spec PR-ESCALATION-033
      it "retrieves transition history outside the issue row lock" do
        lock_state = observe_issue_lock
        allow(timeline_provider).to receive(:fetch_issue_timeline) do
          expect(lock_state[:held]).to be(false)
          [ draft_transition ]
        end

        expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(true)
      end

      # @spec PR-ESCALATION-033
      it "rejects evidence when another scan changes the cycle during history retrieval" do
        allow(timeline_provider).to receive(:fetch_issue_timeline) do
          issue.update!(pr_escalation_started_at: 1.minute.from_now)
          [ draft_transition ]
        end

        expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(false)
        expect(issue.reload.pr_review_phase).to eq("escalated")
        expect(repository_provider).not_to have_received(:remove_label)
      end

      # @spec PR-ESCALATION-033
      it "removes the provider label outside the issue row lock" do
        lock_state = observe_issue_lock
        allow(repository_provider).to receive(:remove_label) { expect(lock_state[:held]).to be(false) }

        expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(true)
      end
    end

    context "when an observed ready cycle receives a draft conversion" do
      let(:issue) do
        create(:issue, :pull_request, project: project, github_number: 42,
          pr_review_phase: "draft", last_scanned_head_sha: head_sha, labels: [ "paid-generated" ])
      end

      before { project.update!(allowed_github_usernames: [ "owner" ]) }

      # @spec PR-ESCALATION-033
      it "accepts trusted ready-cycle conversions in ignored label integration mode" do
        project.update!(label_integration_mode: "ignored")
        ready_data = OpenStruct.new(draft: false, head: pr_data.head)
        travel_to(1.minute.ago) do
          expect(activity.send(:maybe_advance_to_ready, project, issue, ready_data)).to be(true)
        end

        expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(true)
        expect(issue.reload.pr_review_phase).to eq("restarted")
      end

      # @spec PR-ESCALATION-033
      it "keeps a legitimate conversion usable after an unrelated scan advances its timestamp" do
        ready_data = OpenStruct.new(draft: false, head: pr_data.head)
        travel_to(10.minutes.ago) do
          expect(activity.send(:maybe_advance_to_ready, project, issue, ready_data)).to be(true)
        end
        allow(timeline_provider).to receive(:fetch_issue_timeline)
          .and_return([ draft_transition.with(created_at: 5.minutes.ago) ])
        issue.update!(last_pr_scan_at: 1.minute.ago)

        expect(activity.send(:maybe_restart_draft, project, issue, pr_data)).to be(true)
        expect(issue.reload.pr_review_phase).to eq("restarted")
      end

      # @spec PR-ESCALATION-033
      it "does not rebind a prior conversion to a head first observed while already draft" do
        ready_data = OpenStruct.new(draft: false, head: pr_data.head)
        travel_to(10.minutes.ago) do
          expect(activity.send(:maybe_advance_to_ready, project, issue, ready_data)).to be(true)
        end
        allow(timeline_provider).to receive(:fetch_issue_timeline)
          .and_return([ draft_transition.with(created_at: 5.minutes.ago) ])
        issue.update!(last_pr_scan_at: 1.minute.ago, last_scanned_head_sha: "b" * 40)
        moved_draft = OpenStruct.new(draft: true, head: OpenStruct.new(sha: "b" * 40))

        expect(activity.send(:maybe_restart_draft, project, issue, moved_draft)).to be(false)
        expect(issue.reload.pr_review_phase).to eq("ready")
      end
    end

    context "when the PR does not carry the paid-escalated label" do
      let(:issue) do
        create(:issue, :pull_request,
          project: project,
          github_number: 42,
          pr_review_phase: "ready",
          labels: [ "paid-generated" ])
      end

      it "does not call GitHub to remove the label" do
        activity.send(:maybe_restart_draft, project, issue, pr_data)

        expect(repository_provider).not_to have_received(:remove_label)
      end
    end
  end
end
