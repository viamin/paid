# frozen_string_literal: true

require "rails_helper"

RSpec.describe Activities::MergePullRequestActivity do
  let(:activity) { described_class.new }
  let(:project) { create(:project, merge_method: "squash", auto_merge_mode: "all") }
  let(:issue) do
    create(:issue, :pull_request,
      project: project,
      github_number: 42,
      pr_review_phase: "ready")
  end
  let(:provider) { instance_double(Automation::Providers::Github::RepositoryProvider) }

  before do
    allow(Automation::Providers::Resolver).to receive(:repository_for)
      .with(project)
      .and_return(provider)
    allow(Projects::EnsureStandardLabels).to receive(:call_best_effort)
  end

    describe "#execute" do
      # Delegated merge boundary: merging is how delegated delivery work
      # closes, so the bounded merge authorization is rechecked before the
      # merge executes.
      context "with delegated-work boundary rechecks" do
        let(:delegated_project) do
          create(:project, :with_github_installation, merge_method: "squash", auto_merge_mode: "all")
        end
        let(:delegated_pr) do
          create(:issue, :pull_request, project: delegated_project, github_number: 42,
            github_state: "open", pr_review_phase: "ready")
        end
        let(:pr_data) do
          Automation::Providers::Data::PullRequest.new(
            number: 42, title: "Test", body: nil, state: :open, draft: false,
            merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
            base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
            updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
            raw_state: "open"
          )
        end
        let(:delegated_provider) { instance_double(Automation::Providers::Github::RepositoryProvider) }

        before do
          FeatureFlags.enable!(:automation_phases, project: delegated_project)
          FeatureFlags.enable!(:project_delegation, project: delegated_project)
          delegated_project.update!(automation_phase_settings: { "phases" => { "merge" => true } })
          create(:project_delegation_posture, project: delegated_project, level: "bounded_delivery")
          allow(Automation::Providers::Resolver).to receive(:repository_for)
            .with(delegated_project)
            .and_return(delegated_provider)
        end

        def record_current_assessment
          assessment_run = create(:agent_run, :completed, project: delegated_project, issue: delegated_pr)
          assessment_run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(
            assessment_run, { "criteria" => [], "gaps" => [] }
          ) })
        end

        def authorize_delegated_merge
          create(:bounded_delegated_action,
            project: delegated_project,
            issue: delegated_pr,
            action: "merge",
            evidence: Automation::DelegatedActionAdmission.admission_evidence(
              work_item: delegated_pr, action: "merge", acceptance_refs: [ "AC-1" ],
              stop_before_phase: "release_deployment", action_evidence: {
                required_checks: [ "ci" ], review_merge_state: "mergeable",
                dependencies: [], open_followups: []
              }
            ))
        end

        def authorize_delegated_review
          create(:bounded_delegated_action,
            project: delegated_project,
            issue: delegated_pr,
            action: "review",
            evidence: Automation::DelegatedActionAdmission.admission_evidence(
              work_item: delegated_pr, action: "review", acceptance_refs: [ "AC-1" ],
              stop_before_phase: "merge", action_evidence: {
                failure_classification: "review_requested", attempted_recovery: "review",
                current_checks: [ "assessment" ], budget_evidence: "current"
              }
            ))
        end

        it "refuses the merge when the delegated merge authorization was revoked" do # @spec PROJECT-DELEGATION-004
          record_current_assessment
          authorization = authorize_delegated_merge
          authorization.update!(status: "revoked")

          result = activity.execute(project_id: delegated_project.id, pr_number: 42, issue_id: delegated_pr.id)

          expect(result).to include(merged: false, skipped: true)
          expect(Automation::Providers::Resolver).not_to have_received(:repository_for).with(delegated_project)
          expect(delegated_project.auto_merge_attempts.recent.first).to have_attributes(
            issue: delegated_pr,
            status: "blocked",
            reason_code: AutoMergeAttempts::Record::REASON_DELEGATED_BOUNDARY_BLOCKED
          )
          notification = Notification.find_by(source: Automation::DelegatedWorkBoundary::NOTIFICATION_SOURCE)
          expect(notification.metadata).to include("boundary" => "closeout")
          expect(notification.metadata["reasons"]).to include("authorization_lifecycle")
        end

        it "merges and completes the delegated authorization at its exclusive stop" do # @spec PROJECT-DELEGATION-006
          record_current_assessment
          authorization = authorize_delegated_merge
          review_authorization = authorize_delegated_review
          allow(delegated_provider).to receive_messages(
            fetch_pull_request: pr_data,
            merge_pull_request: Automation::Providers::Data::MergeResult.new(
              merged: true, sha: "def456", message: "Merged"
            ),
            add_labels: nil,
            add_comment: nil
          )

          result = activity.execute(project_id: delegated_project.id, pr_number: 42, issue_id: delegated_pr.id)

          expect(result).to include(merged: true)
          expect(delegated_provider).to have_received(:merge_pull_request)
          expect(authorization.reload.status).to eq("completed")
          expect(review_authorization.reload.status).to eq("completed")
          expect(delegated_project.account.account_activity_events.by_action("bounded_action.completed").last)
            .to have_attributes(subject: authorization)
        end
      end

      # @spec AUTOMATION-PHASES-002
      it "does not merge when the merge phase is disabled but auto-merge remains enabled" do
      FeatureFlags.enable!(:automation_phases, project:)
      project.update!(automation_phase_settings: {
        "phases" => { "merge" => false }, "release" => false, "deployment" => false
      })

      result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

      expect(result).to include(merged: false, skipped: true)
      expect(Automation::Providers::Resolver).not_to have_received(:repository_for)
    end

    context "when auto_merge is disabled" do
      before { project.update!(auto_merge_mode: "off") }

      it "returns skipped without calling the provider" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(Automation::Providers::Resolver).not_to have_received(:repository_for)
        expect(project.auto_merge_attempts.recent.first).to have_attributes(
          issue: issue,
          status: "skipped",
          reason_code: AutoMergeAttempts::Record::REASON_AUTO_MERGE_DISABLED
        )
      end

      it "does not update issue phase" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("ready")
      end

      # @spec AUTO-MERGE-008
      it "skips a PR whose only activation is paid-in-full" do
        issue.update!(labels: [ project.feature_activation_label_for("paid_in_full") ])
        allow(Automation::LabelPolicy).to receive(:trusted_user_added_label?).and_return(true)

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(Automation::Providers::Resolver).not_to have_received(:repository_for)
      end
    end

    context "when auto_merge is off but the PR has a trusted paid-auto-merge activation label" do
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
          base_ref: "main", base_sha: "base-sha", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end

      before do
        project.update!(auto_merge_mode: "off")
        issue.update!(labels: [ project.feature_activation_label_for("auto_merge") ])
        allow(Automation::LabelPolicy).to receive(:trusted_user_added_label?)
          .with(project, issue, project.feature_activation_label_for("auto_merge")).and_return(true)
        allow(provider).to receive(:fetch_pull_request)
          .with(repo: project.full_name, number: 42)
          .and_return(pr_data)
        allow(provider).to receive(:merge_pull_request)
          .and_return(Automation::Providers::Data::MergeResult.new(merged: true, sha: "def456", message: "Merged"))
        allow(provider).to receive(:add_labels)
        allow(provider).to receive(:add_comment)
      end

      # @spec AUTO-MERGE-008
      it "merges the activated PR" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).to have_received(:merge_pull_request)
          .with(repo: project.full_name, number: 42, method: :squash, expected_head_sha: "abc")
        expect(issue.reload.pr_review_phase).to eq("merged")
      end

      # @spec AUTO-MERGE-012
      it "rechecks a technical stop recorded after the provider fetch" do
        allow(provider).to receive(:fetch_pull_request) do
          issue.update!(technical_merge_blockers: [ { "key" => "sdk", "reason" => "New failure" } ])
          pr_data
        end

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false)
        expect(provider).not_to have_received(:merge_pull_request)
      end
    end

    context "when the rollout is off and the project uses dependabot-only auto-merge" do
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
          base_ref: "main", base_sha: "base-sha", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end

      before do
        project.update!(auto_merge_mode: "dependabot_only")
        allow(provider).to receive_messages(
          fetch_pull_request: pr_data,
          merge_pull_request: Automation::Providers::Data::MergeResult.new(
            merged: true, sha: "def456", message: "Merged"
          ),
          add_labels: nil,
          add_comment: nil
        )
      end

      # @spec AUTOMATION-PHASES-014
      it "preserves the pre-rollout human PR executor behavior" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).to have_received(:merge_pull_request)
      end
    end

    context "when issue has the paid-skip-auto-merge label" do
      before do
        issue.update!(labels: issue.labels + [ "paid-skip-auto-merge" ])
      end

      it "returns skipped without calling the provider" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(Automation::Providers::Resolver).not_to have_received(:repository_for)
        expect(project.auto_merge_attempts.recent.first).to have_attributes(
          issue: issue,
          status: "skipped",
          reason_code: AutoMergeAttempts::Record::REASON_SKIP_LABEL
        )
      end

      it "does not update issue phase" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("ready")
      end
    end

    # @spec AUTO-MERGE-012
    context "when Paid records an internal technical stop without a label" do
      it "does not invoke the merge provider or request human approval" do
        issue.update!(technical_merge_blockers: [ { "key" => "sdk", "reason" => "SDK control fails" } ])
        expect(Automation::Providers::Resolver).not_to receive(:repository_for)

        result = activity.execute(project_id: project.id, issue_id: issue.id, pr_number: 42)

        expect(result).to include(merged: false, technical_blocked: true)
        expect(issue.reload.labels).to be_empty
      end
    end

    context "when issue has the paid-hold-review label" do
      before do
        issue.update!(labels: issue.labels + [ Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL ])
      end

      # @spec AUTO-MERGE-009
      it "does not merge the review-gated PR" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(Automation::Providers::Resolver).not_to have_received(:repository_for)
        expect(project.auto_merge_attempts.recent.first).to have_attributes(
          issue: issue,
          status: "skipped",
          reason_code: AutoMergeAttempts::Record::REASON_HOLD_FOR_REVIEW
        )
      end
    end

    context "when GitHub has the paid-hold-review label but the local issue is stale" do
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [ Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL ],
          created_at: Time.current, updated_at: Time.current, merged_at: nil,
          url: "https://example.com/pr/42", raw_state: "open"
        )
      end

      before do
        allow(provider).to receive(:fetch_pull_request)
          .with(repo: project.full_name, number: 42)
          .and_return(pr_data)
        allow(provider).to receive(:merge_pull_request)
      end

      # @spec AUTO-MERGE-009
      it "does not merge the review-gated PR" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(provider).not_to have_received(:merge_pull_request)
      end
    end

    context "when an ignored-mode merge control changes during the provider fetch" do
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end

      before do
        project.update!(label_integration_mode: "ignored")
        allow(provider).to receive(:merge_pull_request)
      end

      it "observes a newly persisted review hold" do # @spec LABEL-CONTROL-004
        allow(provider).to receive(:fetch_pull_request) do
          issue.update_column(:hold_for_review, true)
          pr_data
        end

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(provider).not_to have_received(:merge_pull_request)
      end

      it "observes a newly persisted auto-merge skip" do # @spec LABEL-CONTROL-004
        allow(provider).to receive(:fetch_pull_request) do
          issue.update_column(:skip_auto_merge, true)
          pr_data
        end

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(provider).not_to have_received(:merge_pull_request)
      end
    end

    context "when PR is not yet merged" do
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
          base_ref: "main", base_sha: "base-sha", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end
      let(:merge_result) do
        Automation::Providers::Data::MergeResult.new(merged: true, sha: "def456", message: "Merged")
      end

      before do
        allow(provider).to receive(:fetch_pull_request)
          .with(repo: project.full_name, number: 42)
          .and_return(pr_data)
        allow(provider).to receive(:merge_pull_request).and_return(merge_result)
        allow(provider).to receive(:add_labels)
        allow(provider).to receive(:add_comment)
      end

      def allow_source_closure_refresh
        client = instance_double(GithubClient, update_pull_request: nil)
        allow(project).to receive(:client).and_return(client)
        allow(Project).to receive(:find).with(project.id).and_return(project)
        client
      end

      # @spec AUTO-MERGE-010
      it "stops before merge I/O when the fetched HEAD has rejected repair scope evidence" do
        client = allow_source_closure_refresh
        create(:agent_run, :automatic, :failed,
          project: project, issue: issue, goal: "create_pr", focus: "merge_conflict",
          source_pull_request_number: issue.github_number, result_commit_sha: "abc",
          external_metadata: {
            "conflict_repair_scope_assessment" => {
              "status" => "rejected", "explanation" => "Out of scope",
              "base_sha" => "pre-repair", "head_sha" => "abc",
              "integration_base_sha" => "base-sha",
              "base_imported_paths" => [], "repair_authored_paths" => [ "Gemfile" ]
            }
          })

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(client).to have_received(:update_pull_request)
          .with(project.pr_target_repository, 42, body: "\n\n---\n\nTracks #42")
        expect(provider).not_to have_received(:merge_pull_request)
        expect(project.auto_merge_attempts.recent.first).to have_attributes(
          status: "blocked", reason_code: AutoMergeAttempt::REASON_CONFLICT_REPAIR_SCOPE_UNRESOLVED
        )
      end

      # @spec AUTO-MERGE-010
      it "rechecks a conflict-scope stop that appears after scan eligibility but before merge" do
        client = allow_source_closure_refresh
        expect(PullRequests::ConflictRepairScopeGate.call(
          project: project, issue: issue, head_sha: "abc", integration_base_sha: "base-sha"
        )).to be_allowed
        create(:agent_run, :automatic, :failed,
          project: project, issue: issue, goal: "create_pr", focus: "merge_conflict",
          source_pull_request_number: issue.github_number, result_commit_sha: "abc",
          external_metadata: {
            "conflict_repair_scope_assessment" => {
              "status" => "unavailable", "explanation" => "Assessment timed out",
              "base_sha" => "pre-repair", "head_sha" => "abc",
              "integration_base_sha" => "base-sha",
              "base_imported_paths" => [], "repair_authored_paths" => []
            }
          })

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(client).to have_received(:update_pull_request)
          .with(project.pr_target_repository, 42, body: "\n\n---\n\nTracks #42")
        expect(provider).not_to have_received(:merge_pull_request)
      end

      def record_source_closeout_assessment(source_issue)
        issue.update!(parent_issue: source_issue)
        source_run = create(:agent_run, :completed, project: project, issue: source_issue,
          goal: "create_pr", pull_request_number: issue.github_number, pull_request_url: issue.github_url)
        source_run.update!(reconciliation: { "assessment" => {
          "gaps" => [],
          "criteria" => [ { "criterion" => "works", "state" => "satisfied", "evidence" => [ { "label" => "spec:42" } ] } ],
          "source_revision" => Issues::CloseoutEvidence.call(source_issue).digest,
          "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(source_issue),
      "criterion_inventory" => [ { "id" => "works", "criterion" => "works" } ],
          "criterion_inventory_source_revision" => PartialCloseouts::Assessment.intent_revision_for(source_issue),
          "pr_head_sha" => "abc",
          "verification_revision" => PartialCloseouts::Assessment.verification_revision_for(source_run)
        } })
      end

      # @spec MAIN-CI-012
      it "records the final CI denial as a technical block in merge history" do
        reason = "Selected tests require successful full push verification on the current default branch"
        allow(provider).to receive(:merge_pull_request)
          .and_raise(Automation::Providers::RepositoryProvider::TechnicalMergeBlocked, reason)

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false)
        expect(issue.auto_merge_attempts.recent.first).to have_attributes(
          status: "blocked", reason_code: AutoMergeAttempt::REASON_TECHNICAL_MERGE_BLOCKED, sanitized_message: reason
        )
        expect(issue.reload.labels).to be_empty
      end

      it "merges the PR using the project's configured merge method" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).to have_received(:merge_pull_request)
          .with(repo: project.full_name, number: 42, method: :squash, expected_head_sha: "abc")
      end

      it "updates issue phase to merged" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("merged")
      end

      it "clears a prior merge-permission rejection recorded on the issue" do
        issue.update!(merge_permission_rejected_at: 7.hours.ago, merge_permission_rejection_reason: "stale")

        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        issue.reload
        expect(issue.merge_permission_rejected?).to be(false)
        expect(issue.merge_permission_rejection_reason).to be_nil
      end

      it "adds the paid-auto-merged label" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).to have_received(:add_labels)
          .with(repo: project.full_name, number: 42, labels: [ described_class::PAID_AUTO_MERGED_LABEL ])
      end

      # @spec GH-LABELS-001
      it "syncs the standard label catalog before applying the label" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(Projects::EnsureStandardLabels).to have_received(:call_best_effort).with(project: project, logger: anything)
      end

      it "posts an auto-merge comment on the PR" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).to have_received(:add_comment)
          .with(repo: project.full_name, number: 42, body: described_class::AUTO_MERGE_COMMENT)
      end

      it "returns merged: true" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:merged]).to be true
        expect(project.auto_merge_attempts.recent.first).to have_attributes(
          issue: issue,
          actor_path: AutoMergeAttempts::Record::ACTOR_REVIEW_AUTO_MERGE,
          status: "merged"
        )
      end

      # @spec STAGED-CLOSEOUT-ADOPTION-009 STAGED-CLOSEOUT-ADOPTION-010
      it "observes Paid's authoritative merge revision for closeout admission" do
        expect(CloseoutVerifications::ObserveMerge).to receive(:call).with(
          source_pr: issue, merge_commit_sha: "def456"
        )

        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)
      end

      it "refreshes the source closure before auto-merging a Paid-generated PR" do # @spec PARTIAL-CLOSEOUT-050
        source_issue = create(:issue, project: project, github_number: 7)
        record_source_closeout_assessment(source_issue)
        client = instance_double(GithubClient, update_pull_request: nil)
        allow(project).to receive(:client).and_return(client)
        allow(Project).to receive(:find).with(project.id).and_return(project)

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: true)
        expect(client).to have_received(:update_pull_request).with(project.pr_target_repository, 42, body: a_string_including("Closes #7"))
        expect(provider).to have_received(:fetch_pull_request).twice
        expect(provider).to have_received(:merge_pull_request)
      end

      it "defers merge when an already-normalized PR head changes after assessment" do # @spec PARTIAL-CLOSEOUT-050
        source_issue = create(:issue, project: project, github_number: 7)
        record_source_closeout_assessment(source_issue)
        current = pr_data.with(body: "Closes #7")
        pushed = current.with(head_sha: "after-assessment")
        allow(provider).to receive(:fetch_pull_request).and_return(current, pushed)
        client = instance_double(GithubClient, update_pull_request: nil)
        allow(project).to receive(:client).and_return(client)
        allow(Project).to receive(:find).with(project.id).and_return(project)

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(provider).to have_received(:fetch_pull_request).twice
        expect(client).to have_received(:update_pull_request)
          .with(project.pr_target_repository, 42, body: "Tracks #7")
        expect(provider).not_to have_received(:merge_pull_request)
      end

      it "records a retryable blocker when the assessed head cannot be re-fetched" do # @spec PARTIAL-CLOSEOUT-050
        source_issue = create(:issue, project: project, github_number: 7)
        record_source_closeout_assessment(source_issue)
        current = pr_data.with(body: "Closes #7")
        provider_error = Automation::Providers::RepositoryProvider::ProviderError.new("GitHub unavailable")
        allow(provider).to receive(:fetch_pull_request).and_invoke(->(**) { current }, ->(**) { raise provider_error })

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(provider).not_to have_received(:merge_pull_request)
        expect(project.auto_merge_attempts.recent.first).to have_attributes(
          status: "blocked", reason_code: AutoMergeAttempt::REASON_SOURCE_CLOSURE_REFRESH_FAILED
        )
      end

      it "records a retryable blocker when the source closure update is rate limited" do # @spec PARTIAL-CLOSEOUT-050
        source_issue = create(:issue, project: project, github_number: 7)
        record_source_closeout_assessment(source_issue)
        client = instance_double(GithubClient)
        allow(client).to receive(:update_pull_request).and_raise(GithubClient::RateLimitError)
        allow(project).to receive(:client).and_return(client)
        allow(Project).to receive(:find).with(project.id).and_return(project)

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(provider).not_to have_received(:merge_pull_request)
        expect(project.auto_merge_attempts.recent.first).to have_attributes(
          status: "blocked", reason_code: AutoMergeAttempt::REASON_SOURCE_CLOSURE_REFRESH_FAILED
        )
      end

      it "delivers merge subscription notifications" do
        expect(IssueMergeSubscriptions::Deliver).to receive(:call)
          .with(issue: issue, event: :merged)

        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)
      end
    end

    # @spec INTENT-MERGE-GUARD-003 @spec INTENT-MERGE-GUARD-004
    # @spec INTENT-MERGE-GUARD-005 @spec INTENT-MERGE-GUARD-006
    # @spec INTENT-MERGE-GUARD-008
    context "when the PR belongs to a feature under complete intent-conformance enforcement" do
      let(:feature_intent) do
        create(:feature_intent, project: project, status: "released", approved_design_revision: "rev1")
      end
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "current_head", head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end
      let(:merge_result) do
        Automation::Providers::Data::MergeResult.new(merged: true, sha: "def456", message: "Merged")
      end

      before do
        project.account.tenant_setting!.update!(features: {
          "approved_intent_amendments" => true,
          "intent_conformance_enforcement" => true
        })
        create(:feature_intent_issue, feature_intent: feature_intent, issue: issue)
        allow(provider).to receive(:fetch_pull_request)
          .with(repo: project.full_name, number: 42)
          .and_return(pr_data)
        allow(provider).to receive(:merge_pull_request).and_return(merge_result)
        allow(provider).to receive(:add_labels)
        allow(provider).to receive(:add_comment)
      end

      # @spec INTENT-MERGE-GUARD-003 — a new commit pushed after the scan-time
      # verdict was recorded (the verdict is bound to an older head) blocks
      # merge even though the PR is otherwise mergeable.
      it "blocks merge when a push happened after the verdict was recorded (scan-to-merge race)" do
        create(:intent_conformance_verdict, project: project, issue: issue,
          pr_head_sha: "head_before_push", approved_design_revision: "rev1", outcome: "within_scope")

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(provider).not_to have_received(:merge_pull_request)
        expect(project.auto_merge_attempts.recent.first).to have_attributes(
          status: "blocked",
          reason_code: AutoMergeAttempts::Record::REASON_INTENT_CONFORMANCE_BLOCKED
        )
      end

      # @spec INTENT-MERGE-GUARD-004 — a design amendment that opened after the
      # scan (moving the feature to `revising`) blocks merge even when the
      # cached scan-time signals already decided to merge.
      it "blocks merge when a design amendment opened after the verdict was recorded (scan-to-merge race)" do
        create(:intent_conformance_verdict, project: project, issue: issue,
          pr_head_sha: "current_head", approved_design_revision: "rev1", outcome: "within_scope")
        feature_intent.update!(status: "revising")

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(provider).not_to have_received(:merge_pull_request)
      end

      # @spec INTENT-MERGE-GUARD-005
      it "blocks merge while a design-amendment hold is active on the issue" do
        create(:intent_conformance_verdict, project: project, issue: issue,
          pr_head_sha: "current_head", approved_design_revision: "rev1", outcome: "within_scope")
        amendment = create(:design_amendment, project: project, feature_intent: feature_intent)
        create(:design_amendment_pause, design_amendment: amendment, issue: issue, status: "held")

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(provider).not_to have_received(:merge_pull_request)
      end

      # @spec INTENT-MERGE-GUARD-002 — no verdict has ever been recorded for
      # this PR; a missing verdict never passes by default.
      it "blocks merge when no verdict has been recorded" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, skipped: true)
        expect(provider).not_to have_received(:merge_pull_request)
      end

      # @spec INTENT-MERGE-GUARD-006
      it "merges when the current verdict is within_scope for the exact head and approved revision" do
        create(:intent_conformance_verdict, project: project, issue: issue,
          pr_head_sha: "current_head", approved_design_revision: "rev1", outcome: "within_scope")

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:merged]).to be true
        expect(provider).to have_received(:merge_pull_request)
      end
    end

    context "when merging a PR that was escalated" do
      let(:issue) do
        create(:issue, :pull_request,
          project: project,
          github_number: 42,
          pr_review_phase: "escalated",
          labels: [ "paid-generated", described_class::PAID_ESCALATED_LABEL ])
      end
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end
      let(:merge_result) do
        Automation::Providers::Data::MergeResult.new(merged: true, sha: "def456", message: "Merged")
      end

      before do
        allow(provider).to receive(:fetch_pull_request)
          .with(repo: project.full_name, number: 42)
          .and_return(pr_data)
        allow(provider).to receive(:merge_pull_request).and_return(merge_result)
        allow(provider).to receive(:add_labels)
        allow(provider).to receive(:add_comment)
        allow(provider).to receive(:remove_label)
      end

      it "removes the paid-escalated label on the host" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).to have_received(:remove_label)
          .with(repo: project.full_name, number: 42, label: described_class::PAID_ESCALATED_LABEL)
      end

      it "strips the paid-escalated label from the issue's labels" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.labels).not_to include(described_class::PAID_ESCALATED_LABEL)
      end

      it "does not abort the merge when host label removal fails" do
        allow(provider).to receive(:remove_label)
          .and_raise(Automation::Providers::RepositoryProvider::ProviderError, "boom")

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:merged]).to be true
        expect(issue.reload.pr_review_phase).to eq("merged")
      end
    end

    context "when merging a PR that was not escalated" do
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end
      let(:merge_result) do
        Automation::Providers::Data::MergeResult.new(merged: true, sha: "def456", message: "Merged")
      end

      before do
        allow(provider).to receive(:fetch_pull_request)
          .with(repo: project.full_name, number: 42)
          .and_return(pr_data)
        allow(provider).to receive(:merge_pull_request).and_return(merge_result)
        allow(provider).to receive(:add_labels)
        allow(provider).to receive(:add_comment)
        allow(provider).to receive(:remove_label)
      end

      it "does not call remove_label" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).not_to have_received(:remove_label)
      end
    end

    context "when PR is already merged" do
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :closed, draft: false,
          merged: true, mergeable: false, head_sha: "abc", head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: Time.current, url: "https://example.com/pr/42",
          raw_state: "closed"
        )
      end

      before do
        allow(provider).to receive(:fetch_pull_request)
          .with(repo: project.full_name, number: 42)
          .and_return(pr_data)
        allow(provider).to receive(:merge_pull_request)
        allow(provider).to receive(:add_labels)
        allow(provider).to receive(:add_comment)
      end

      it "skips the merge call" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).not_to have_received(:merge_pull_request)
      end

      it "still updates issue phase to merged" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("merged")
      end

      # @spec AUTO-MERGE-010
      it "reconciles an out-of-band merge despite rejected current-HEAD repair scope evidence" do
        create(:agent_run, :automatic, :failed,
          project: project, issue: issue, goal: "create_pr", focus: "merge_conflict",
          source_pull_request_number: issue.github_number, result_commit_sha: "abc",
          external_metadata: {
            "conflict_repair_scope_assessment" => {
              "status" => "rejected", "explanation" => "Out of scope",
              "base_sha" => "pre-repair", "head_sha" => "abc",
              "base_imported_paths" => [], "repair_authored_paths" => [ "Gemfile" ]
            }
          })

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: true)
        expect(issue.reload.pr_review_phase).to eq("merged")
        expect(provider).not_to have_received(:merge_pull_request)
        expect(issue.auto_merge_attempts).to be_empty
      end

      it "clears a prior merge-permission rejection recorded on the issue" do
        issue.update!(merge_permission_rejected_at: 7.hours.ago, merge_permission_rejection_reason: "stale")

        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.merge_permission_rejected?).to be(false)
      end

      it "does not add the paid-auto-merged label (may have been merged manually)" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).not_to have_received(:add_labels)
      end

      it "does not post an auto-merge comment" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).not_to have_received(:add_comment)
      end

      it "delivers merge subscription notifications" do
        expect(IssueMergeSubscriptions::Deliver).to receive(:call)
          .with(issue: issue, event: :merged)

        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)
      end

      it "does not persist a paid merge attempt for an out-of-band merge" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.auto_merge_attempts).to be_empty
      end
    end

    context "when labeling fails after merge" do
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end
      let(:merge_result) do
        Automation::Providers::Data::MergeResult.new(merged: true, sha: "def456", message: "Merged")
      end

      before do
        allow(provider).to receive_messages(
          fetch_pull_request: pr_data,
          merge_pull_request: merge_result
        )
        allow(provider).to receive(:add_labels)
          .and_raise(Automation::Providers::RepositoryProvider::ProviderError, "Not found")
        allow(provider).to receive(:add_comment)
      end

      it "does not raise and still returns merged: true" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:merged]).to be true
        expect(provider).to have_received(:add_labels)
      end
    end

    context "when commenting fails after merge" do
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end
      let(:merge_result) do
        Automation::Providers::Data::MergeResult.new(merged: true, sha: "def456", message: "Merged")
      end

      before do
        allow(provider).to receive_messages(
          fetch_pull_request: pr_data,
          merge_pull_request: merge_result,
          add_labels: nil
        )
        allow(provider).to receive(:add_comment)
          .and_raise(Automation::Providers::RepositoryProvider::ProviderError, "Not found")
      end

      it "does not raise and still returns merged: true" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:merged]).to be true
        expect(provider).to have_received(:add_comment)
      end
    end

    context "when merge fails with a provider error" do
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end

      before do
        allow(provider).to receive(:fetch_pull_request).and_return(pr_data)
        allow(provider).to receive(:merge_pull_request)
          .and_raise(Automation::Providers::RepositoryProvider::ProviderError, "Merge conflict")
      end

      it "returns merged: false" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:merged]).to be false
      end

      it "does not update issue phase" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("ready")
      end

      it "does not add the label" do
        allow(provider).to receive(:add_labels)

        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).not_to have_received(:add_labels)
      end

      it "does not deliver merge subscription notifications" do
        expect(IssueMergeSubscriptions::Deliver).not_to receive(:call)

        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)
      end
    end

    context "when merge fails with a GitHub App permission rejection" do
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end
      let(:rejection_message) do
        "403 - refusing to allow a GitHub App to create or update workflow " \
          "`.github/workflows/ci.yml` without `workflows` permission"
      end
      let(:client) { instance_double(GithubClient) }

      before do
        allow(provider).to receive(:fetch_pull_request).and_return(pr_data)
        allow(provider).to receive(:merge_pull_request)
          .and_raise(Automation::Providers::RepositoryProvider::ProviderError, rejection_message)
        allow(GithubClient).to receive(:new).and_return(client)
        allow(client).to receive_messages(
          authenticated_login: "paid-bot",
          recent_issue_comments: []
        )
        allow(client).to receive(:add_comment)
      end

      it "returns merged: false" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:merged]).to be false
      end

      it "records the rejection on the issue" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        issue.reload
        expect(issue.merge_permission_rejected?).to be(true)
        expect(issue.merge_permission_rejection_reason).to eq(rejection_message)
        expect(project.auto_merge_attempts.recent.first).to have_attributes(
          issue: issue,
          status: "blocked",
          reason_code: AutoMergeAttempts::Record::REASON_MISSING_WORKFLOWS_PERMISSION,
          credential_mode: "pat"
        )
      end

      it "posts a comment explaining the actionable cause" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(client).to have_received(:add_comment) do |repo, number, body|
          expect(repo).to eq(project.full_name)
          expect(number).to eq(42)
          expect(body).to include("Auto-merge blocked: missing GitHub App permission")
          expect(body).to include("workflows")
        end
      end

      it "does not post a duplicate comment when one already exists" do
        existing = double(
          body: "<!-- paid: merge-permission-rejection --> earlier",
          user: double(login: "paid-bot")
        )
        allow(client).to receive_messages(
          authenticated_login: "paid-bot",
          recent_issue_comments: [ existing ]
        )

        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(client).not_to have_received(:add_comment)
      end

      it "ignores a matching marker from a different author" do
        spoof = double(
          body: "<!-- paid: merge-permission-rejection --> earlier",
          user: double(login: "someone-else")
        )
        allow(client).to receive_messages(
          authenticated_login: "paid-bot",
          recent_issue_comments: [ spoof ]
        )

        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(client).to have_received(:add_comment)
      end

      it "does not post a comment when fetching recent comments fails" do
        allow(client).to receive(:recent_issue_comments)
          .and_raise(GithubClient::Error, "temporary outage")

        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(client).not_to have_received(:add_comment)
      end

      it "skips the next attempt within the cooldown window without calling the provider" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).to have_received(:fetch_pull_request).twice
        expect(provider).to have_received(:merge_pull_request).once
        expect(project.auto_merge_attempts.recent.first).to have_attributes(
          issue: issue,
          status: "skipped",
          reason_code: AutoMergeAttempts::Record::REASON_MERGE_PERMISSION_COOLDOWN
        )
      end

      it "still observes an out-of-band merge during the cooldown and clears the blocked state" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        merged_pr_data = Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :closed, draft: false,
          merged: true, mergeable: false, head_sha: "abc", head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: Time.current, url: "https://example.com/pr/42",
          raw_state: "closed"
        )
        allow(provider).to receive(:fetch_pull_request).and_return(merged_pr_data)

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result[:merged]).to be true
        expect(provider).to have_received(:merge_pull_request).once
        expect(issue.reload.pr_review_phase).to eq("merged")
        expect(issue.merge_permission_rejected?).to be(false)
      end

      it "retries after the cooldown window has elapsed" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        travel (Issue::MERGE_PERMISSION_RETRY_COOLDOWN + 1.minute) do
          activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)
        end

        expect(provider).to have_received(:fetch_pull_request).twice
      end
    end

    context "when merge fails with a GitHub App permission rejection and PAT fallback is configured" do
      let(:fallback_token) { create(:github_token, account: project.account) }
      let(:project) do
        create(:project, :with_github_installation, merge_method: "squash", auto_merge_mode: "all")
      end
      let(:issue) do
        create(:issue, :pull_request, project: project, github_number: 42, pr_review_phase: "ready")
      end
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "a" * 40, head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end
      let(:rejection_message) do
        "403 - refusing to allow a GitHub App to create or update workflow " \
          "`.github/workflows/ci.yml` without `workflows` permission"
      end
      # Both the fallback token's client and (in the "also fails" context)
      # project.client's App credential resolve through GithubClient.new —
      # stubbed once here so identity doesn't depend on which GithubToken/
      # Project instance the activity happens to load internally.
      let(:client) { instance_double(GithubClient) }

      before do
        project.update!(git_push_pat_fallback_enabled: true, git_push_fallback_token: fallback_token)
        allow(provider).to receive(:fetch_pull_request).and_return(pr_data)
        allow(provider).to receive(:merge_pull_request)
          .and_raise(Automation::Providers::RepositoryProvider::ProviderError, rejection_message)
        allow(GithubClient).to receive(:new).and_return(client)
        allow(client).to receive_messages(authenticated_login: "paid-bot",
          pull_request_ci_context: { head: "a" * 40, base: "b" * 40, base_ref: "main", default_branch: "main", default_sha: "b" * 40 },
          file_content: '{"mode":"disabled"}', full_verification_runs: [])
      end

      # @spec AUTO-MERGE-012
      it "does not bypass a newly recorded technical stop with fallback credentials" do
        allow(provider).to receive(:merge_pull_request) do
          issue.update!(technical_merge_blockers: [ { "key" => "sdk", "reason" => "New failure" } ])
          raise Automation::Providers::RepositoryProvider::ProviderError, rejection_message
        end
        expect(client).not_to receive(:merge_pull_request)

        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false)
        expect(issue.reload.merge_permission_rejected?).to be(false)
      end

      context "when the fallback merge succeeds" do
        before do
          allow(client).to receive(:merge_pull_request)
            .and_return({ merged: true, sha: "def456", message: "Merged" })
          allow(provider).to receive(:add_labels)
          allow(provider).to receive(:add_comment)
        end

        it "returns merged: true" do
          result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

          expect(result[:merged]).to be true
        end

        it "updates issue phase to merged" do
          activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

          expect(issue.reload.pr_review_phase).to eq("merged")
        end

        # @spec STAGED-CLOSEOUT-ADOPTION-010
        it "persists the fallback merge revision for closeout reconciliation" do
          activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

          expect(issue.reload.merged_commit_sha).to eq("def456")
        end

        it "does not record a merge-permission rejection on the issue" do
          activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

          expect(issue.reload.merge_permission_rejected?).to be(false)
          expect(project.auto_merge_attempts.recent.first).to have_attributes(
            issue: issue,
            status: "merged",
            credential_mode: "pat_fallback"
          )
        end

        it "still labels and comments via the App-authenticated provider" do
          activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

          expect(provider).to have_received(:add_labels)
            .with(repo: project.full_name, number: 42, labels: [ described_class::PAID_AUTO_MERGED_LABEL ])
        end

        it "retries with the same repo, PR number, and merge method as the primary attempt" do
          activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

          expect(client).to have_received(:merge_pull_request)
            .with(project.full_name, 42, merge_method: "squash", commit_title: nil, commit_message: nil,
              expected_head_sha: "a" * 40)
        end
      end

      context "when the fallback merge also hits a permission rejection" do
        before do
          allow(Github::AppInstallation).to receive(:token_for).and_return("fake-app-installation-token")
          allow(client).to receive(:merge_pull_request)
            .and_raise(GithubClient::Error, rejection_message)
          allow(client).to receive(:recent_issue_comments).and_return([])
          allow(client).to receive(:add_comment)
        end

        it "returns merged: false" do
          result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

          expect(result[:merged]).to be false
        end

        it "records the rejection on the issue" do
          activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

          expect(issue.reload.merge_permission_rejected?).to be(true)
          expect(project.auto_merge_attempts.recent.first).to have_attributes(
            issue: issue,
            status: "blocked",
            reason_code: AutoMergeAttempts::Record::REASON_MISSING_WORKFLOWS_PERMISSION,
            credential_mode: "pat_fallback"
          )
        end

        it "posts a comment noting the fallback credential also failed" do
          activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

          expect(client).to have_received(:add_comment) do |_repo, _number, body|
            expect(body).to include("PAT push-fallback credential also could not merge")
          end
        end
      end

      context "when the fallback merge fails transiently" do
        before do
          allow(Github::AppInstallation).to receive(:token_for).and_return("fake-app-installation-token")
          allow(client).to receive(:merge_pull_request)
            .and_raise(GithubClient::Error, "502 Bad Gateway")
          allow(client).to receive(:recent_issue_comments)
          allow(client).to receive(:add_comment)
        end

        it "returns merged: false and still records the primary permission rejection cooldown" do
          result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

          expect(result[:merged]).to be false
          expect(issue.reload.merge_permission_rejected?).to be(true)
          expect(issue.merge_permission_rejection_reason).to eq(rejection_message)
          expect(project.auto_merge_attempts.recent.first).to have_attributes(
            issue: issue,
            status: "blocked",
            reason_code: AutoMergeAttempts::Record::REASON_MISSING_WORKFLOWS_PERMISSION,
            credential_mode: "pat_fallback"
          )
        end

        it "does not post the merge-permission comment" do
          activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

          expect(client).not_to have_received(:recent_issue_comments)
          expect(client).not_to have_received(:add_comment)
        end

        it "skips the next merge attempt until the cooldown expires" do
          activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)
          activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

          expect(provider).to have_received(:fetch_pull_request).twice
          expect(provider).to have_received(:merge_pull_request).once
          expect(client).to have_received(:merge_pull_request).once
        end
      end
    end

    context "when the pre-merge fetch raises a provider error" do
      before do
        allow(provider).to receive(:fetch_pull_request)
          .and_raise(Automation::Providers::RepositoryProvider::ProviderError, "no GitHub client")
      end

      it "returns merged: false with the error instead of raising" do
        result = activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(result).to include(merged: false, pr_number: 42, error: "no GitHub client")
      end

      it "does not update issue phase" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("ready")
      end
    end

    context "with different merge methods" do
      let(:pr_data) do
        Automation::Providers::Data::PullRequest.new(
          number: 42, title: "Test", body: nil, state: :open, draft: false,
          merged: false, mergeable: true, head_sha: "abc", head_ref: "feature",
          base_ref: "main", author_login: "user", labels: [], created_at: Time.current,
          updated_at: Time.current, merged_at: nil, url: "https://example.com/pr/42",
          raw_state: "open"
        )
      end
      let(:merge_result) do
        Automation::Providers::Data::MergeResult.new(merged: true, sha: "def456", message: "Merged")
      end

      before do
        project.update!(merge_method: "rebase")
        allow(provider).to receive_messages(
          fetch_pull_request: pr_data,
          merge_pull_request: merge_result,
          add_labels: nil,
          add_comment: nil
        )
      end

      it "uses the project's configured merge method" do
        activity.execute(project_id: project.id, pr_number: 42, issue_id: issue.id)

        expect(provider).to have_received(:merge_pull_request)
          .with(repo: project.full_name, number: 42, method: :rebase, expected_head_sha: "abc")
      end
    end
  end
end
