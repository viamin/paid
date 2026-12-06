# frozen_string_literal: true

require "rails_helper"
require "ostruct"

# @spec AUTO-MERGE-003
RSpec.describe DependabotAutoMergeJob do
  let(:project) { create(:project, auto_merge_mode: "dependabot_only") }
  let(:client) { instance_double(GithubClient) }
  let(:issue) { create(:issue, :pull_request, project: project, github_number: 42) }

  let(:dependabot_pr) do
    OpenStruct.new(
      number: 42,
      title: "Bump rails from 7.0.0 to 7.1.0",
      user: OpenStruct.new(login: "dependabot[bot]"),
      head: OpenStruct.new(sha: "d" * 40),
      base: OpenStruct.new(sha: "base-sha"),
      merged_at: nil,
      mergeable: true
    )
  end

  let(:green_checks) do
    [ { conclusion: "success", name: "ci" } ]
  end

  before do
    allow(GithubClient).to receive(:new).and_return(client)
    allow(client).to receive_messages(
      authenticated_login: "paid-bot",
      pull_requests: [ dependabot_pr ],
      pull_request: dependabot_pr,
      check_runs_for_ref: green_checks,
      workflow_runs_for_sha: [ { id: 1, workflow_id: 1, name: "CI", status: "completed", conclusion: "success", head_sha: "d" * 40 } ],
      combined_status: { state: "success", total_count: 1 },
      recent_issue_comments: [],
      pull_request_ci_context: { head: "d" * 40, base: "b" * 40, base_ref: "main", default_branch: "main", default_sha: "b" * 40 },
      file_content: '{"mode":"disabled"}',
      full_verification_runs: []
    )
    allow(client).to receive(:merge_pull_request)
    allow(client).to receive(:add_labels_to_issue)
    allow(client).to receive(:add_comment)
    allow(Projects::EnsureStandardLabels).to receive(:call_best_effort)
  end

  # @spec STAGED-CI-003
  it "rechecks staged evidence at the final dependency merge boundary" do
    project.update!(review_settings: { "ci_stages" => { "ready_checks" => [ "Ready CI" ] } })
    dependabot_pr.draft = false
    issue
    allow(client).to receive(:check_runs_for_ref).and_return([])
    result = described_class.new.send(:merge_dependabot_pr_with, client, project, dependabot_pr, credential_mode: "pat")
    expect(result).to be(false)
    expect(client).not_to have_received(:merge_pull_request)
  end

  describe "#perform" do
    # @spec AUTO-MERGE-012
    it "preserves an internal technical stop without writing a human-review label" do
      issue.update!(technical_merge_blockers: [ { "key" => "ci", "reason" => "A reproduced failure remains" } ])

      described_class.perform_now(project.id, pr_number: 42)

      expect(client).not_to have_received(:merge_pull_request)
      expect(client).not_to have_received(:add_labels_to_issue)
      expect(project.auto_merge_attempts.last.reason_code).to eq("technical_merge_blocked")
    end

    it "merges a Dependabot PR when all conditions are met" do
      issue

      described_class.perform_now(project.id)

      expect(client).to have_received(:pull_requests).with(project.full_name, state: "open")
      expect(client).to have_received(:pull_request).with(project.full_name, 42)
      expect(client).to have_received(:merge_pull_request).with(
        project.full_name, 42,
        merge_method: project.merge_method,
        expected_head_sha: "d" * 40
      )
      expect(client).to have_received(:add_labels_to_issue).with(
        project.full_name, 42, [ "paid-auto-merged-dependabot" ]
      )
      expect(client).to have_received(:add_comment)
      expect(project.auto_merge_attempts.recent.first).to have_attributes(
        issue: issue,
        actor_path: AutoMergeAttempts::Record::ACTOR_DEPENDABOT_AUTO_MERGE,
        status: "merged",
        credential_mode: "pat"
      )
    end

    # @spec AUTO-MERGE-010
    it "stops before merge I/O when the fetched HEAD has rejected repair scope evidence" do
      create(:agent_run, :automatic, :failed,
        project: project, issue: issue, goal: "create_pr", focus: "merge_conflict",
        source_pull_request_number: issue.github_number, result_commit_sha: "d" * 40,
        external_metadata: {
          "conflict_repair_scope_assessment" => {
            "status" => "rejected", "explanation" => "Out of scope",
            "base_sha" => "pre-repair", "head_sha" => "d" * 40,
            "integration_base_sha" => "base-sha",
            "base_imported_paths" => [], "repair_authored_paths" => [ "Gemfile" ]
          }
        })

      described_class.perform_now(project.id, pr_number: 42)

      expect(client).not_to have_received(:merge_pull_request)
      expect(project.auto_merge_attempts.recent.first).to have_attributes(
        status: "blocked", reason_code: AutoMergeAttempt::REASON_CONFLICT_REPAIR_SCOPE_UNRESOLVED
      )
    end

    # @spec AUTO-MERGE-010
    it "binds the merge to the HEAD accepted by the final scope gate" do
      issue
      allow(client).to receive(:merge_pull_request).with(
        project.full_name, 42,
        merge_method: project.merge_method,
        expected_head_sha: "d" * 40
      ).and_raise(GithubClient::ApiError.new("Head SHA was modified", status: 409))

      described_class.perform_now(project.id, pr_number: 42)

      expect(client).to have_received(:merge_pull_request).with(
        project.full_name, 42,
        merge_method: project.merge_method,
        expected_head_sha: "d" * 40
      )
      expect(client).not_to have_received(:add_labels_to_issue)
      expect(project.auto_merge_attempts.recent.first).to have_attributes(
        status: "failed",
        reason_code: AutoMergeAttempts::Record::REASON_EXPECTED_MERGE_FAILURE
      )
    end

    # @spec GH-LABELS-001
    it "syncs the standard label catalog before applying the auto-merged label" do
      issue

      described_class.perform_now(project.id)

      expect(Projects::EnsureStandardLabels).to have_received(:call_best_effort).with(project: project)
    end

    it "skips when project has auto_merge_mode off" do
      project.update!(auto_merge_mode: "off")

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "makes no GitHub API calls when auto-merge is off and no PR is activated" do
      project.update!(auto_merge_mode: "off")
      issue

      described_class.perform_now(project.id, pr_number: 42)

      expect(client).not_to have_received(:pull_request)
      expect(client).not_to have_received(:merge_pull_request)
    end

    # @spec AUTOMATION-PHASES-002
    it "does not merge a Dependabot PR from a webhook when the merge phase is disabled" do
      issue
      FeatureFlags.enable!(:automation_phases, project:)
      project.update!(automation_phase_settings: {
        "phases" => { "merge" => false }, "release" => false, "deployment" => false
      })

      described_class.perform_now(project.id, pr_number: 42)

      expect(client).not_to have_received(:pull_request)
      expect(client).not_to have_received(:merge_pull_request)
    end

    context "when auto-merge is off but the Dependabot PR has a trusted activation label" do
      it "merges the labeled PR only" do
        project.update!(auto_merge_mode: "off")
        issue.update!(labels: [ project.feature_activation_label_for("auto_merge") ])
        allow(Automation::LabelPolicy).to receive(:trusted_user_added_label?)
          .with(project, issue, project.feature_activation_label_for("auto_merge")).and_return(true)

        described_class.perform_now(project.id)

        expect(client).to have_received(:merge_pull_request).with(
          project.full_name, 42,
          merge_method: project.merge_method,
          expected_head_sha: "d" * 40
        )
      end

      # @spec AUTO-MERGE-008
      it "does not merge unlabeled Dependabot PRs" do
        project.update!(auto_merge_mode: "off")
        issue

        described_class.perform_now(project.id)

        expect(client).not_to have_received(:merge_pull_request)
      end

      # @spec AUTO-MERGE-008
      it "does not let paid-in-full alone authorize the merge" do
        project.update!(auto_merge_mode: "off")
        issue.update!(labels: [ project.feature_activation_label_for("paid_in_full") ])
        allow(Automation::LabelPolicy).to receive(:trusted_user_added_label?).and_return(true)

        described_class.perform_now(project.id)

        expect(client).not_to have_received(:merge_pull_request)
      end
    end

    it "skips when CI checks are not green" do
      issue
      allow(client).to receive(:check_runs_for_ref).and_return(
        [ { conclusion: "failure", name: "ci" } ]
      )

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
      expect(project.auto_merge_attempts.recent.first).to have_attributes(
        status: "skipped",
        reason_code: AutoMergeAttempts::Record::REASON_CHECKS_NOT_GREEN
      )
    end

    it "skips when CI checks are pending (no conclusion)" do
      allow(client).to receive(:check_runs_for_ref).and_return(
        [ { conclusion: nil, name: "ci" } ]
      )

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "skips when PR is not mergeable" do
      dependabot_pr.mergeable = false

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "skips when PR has the paid-skip-auto-merge label" do
      issue
      labeled_pr = OpenStruct.new(
        number: 42,
        title: "Bump rails from 7.0.0 to 7.1.0",
        user: OpenStruct.new(login: "dependabot[bot]"),
        head: OpenStruct.new(sha: "d" * 40),
        merged_at: nil,
        mergeable: true,
        labels: [ OpenStruct.new(name: "paid-skip-auto-merge") ]
      )
      allow(client).to receive_messages(pull_requests: [ labeled_pr ], pull_request: labeled_pr)

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
      expect(project.auto_merge_attempts.recent.first).to have_attributes(
        status: "skipped",
        reason_code: AutoMergeAttempts::Record::REASON_SKIP_LABEL
      )
    end

    # @spec AUTO-MERGE-009
    it "does not merge a review-held Dependabot PR from the bulk executor" do
      issue
      labeled_pr = dependabot_pr_with_label(Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL)
      allow(client).to receive_messages(pull_requests: [ labeled_pr ], pull_request: labeled_pr)

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
      expect(project.auto_merge_attempts.recent.first).to have_attributes(
        status: "skipped",
        reason_code: AutoMergeAttempts::Record::REASON_HOLD_FOR_REVIEW
      )
    end

    # @spec AUTO-MERGE-009
    it "does not merge a review-held Dependabot PR from the webhook executor" do
      issue
      labeled_pr = dependabot_pr_with_label(Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL)
      allow(client).to receive(:pull_request).and_return(labeled_pr)

      described_class.perform_now(project.id, pr_number: 42)

      expect(client).not_to have_received(:merge_pull_request)
      expect(project.auto_merge_attempts.recent.first).to have_attributes(
        status: "skipped",
        reason_code: AutoMergeAttempts::Record::REASON_HOLD_FOR_REVIEW
      )
    end

    it "skips when PR is not authored by Dependabot" do
      human_pr = OpenStruct.new(
        number: 43,
        title: "Fix bug",
        user: OpenStruct.new(login: "viamin"),
        head: OpenStruct.new(sha: "aaa111"),
        merged_at: nil,
        mergeable: true
      )
      allow(client).to receive(:pull_requests).and_return([ human_pr ])

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "skips when PR is already merged" do
      merged_pr = OpenStruct.new(
        number: 42,
        title: "Bump rails from 7.0.0 to 7.1.0",
        user: OpenStruct.new(login: "dependabot[bot]"),
        head: OpenStruct.new(sha: "d" * 40),
        merged_at: Time.current,
        mergeable: true
      )
      allow(client).to receive(:pull_requests).and_return([ merged_pr ])

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "merges the second PR when the first has failing CI" do
      failing_pr = OpenStruct.new(
        number: 99,
        title: "Bump a from 1.0 to 2.0",
        user: OpenStruct.new(login: "dependabot[bot]"),
        head: OpenStruct.new(sha: "fail123"),
        merged_at: nil,
        mergeable: true
      )
      allow(client).to receive(:pull_requests).and_return([ failing_pr, dependabot_pr ])
      allow(client).to receive(:pull_request).and_return(failing_pr, dependabot_pr)
      allow(client).to receive(:check_runs_for_ref) do |_repo, sha|
        sha == "fail123" ? [ { conclusion: "failure", name: "ci" } ] : green_checks
      end

      described_class.perform_now(project.id)

      expect(client).to have_received(:merge_pull_request).with(
        project.full_name, 42,
        merge_method: project.merge_method,
        expected_head_sha: "d" * 40
      )
    end

    it "stops after the first successful merge" do
      green_pr_2 = OpenStruct.new(
        number: 100,
        title: "Bump b from 2.0 to 3.0",
        user: OpenStruct.new(login: "dependabot[bot]"),
        head: OpenStruct.new(sha: "green456"),
        merged_at: nil,
        mergeable: true
      )
      allow(client).to receive(:pull_requests).and_return([ dependabot_pr, green_pr_2 ])
      allow(client).to receive(:pull_request).and_return(dependabot_pr, green_pr_2)

      described_class.perform_now(project.id)

      expect(client).to have_received(:merge_pull_request).once
      expect(client).to have_received(:merge_pull_request).with(
        project.full_name, 42,
        merge_method: project.merge_method,
        expected_head_sha: "d" * 40
      )
    end

    it "fetches full PR lazily and skips unneeded fetches after merge" do
      unmergeable_pr = OpenStruct.new(
        number: 50,
        title: "Bump c from 3.0 to 4.0",
        user: OpenStruct.new(login: "dependabot[bot]"),
        head: OpenStruct.new(sha: "conflict789"),
        merged_at: nil,
        mergeable: false
      )
      allow(client).to receive(:pull_requests).and_return([ unmergeable_pr, dependabot_pr ])
      allow(client).to receive(:pull_request).and_return(unmergeable_pr, dependabot_pr)

      described_class.perform_now(project.id)

      expect(client).to have_received(:pull_request).with(project.full_name, 50)
      expect(client).to have_received(:pull_request).with(project.full_name, 42)
      expect(client).to have_received(:merge_pull_request).once
    end

    it "skips when no Dependabot PRs are found" do
      allow(client).to receive(:pull_requests).and_return([])

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "accepts a specific pr_number parameter" do
      described_class.perform_now(project.id, pr_number: 42)

      expect(client).to have_received(:pull_request).with(project.full_name, 42)
      expect(client).to have_received(:merge_pull_request)
    end

    it "accepts dependabot-preview[bot] as author" do
      preview_pr = OpenStruct.new(
        number: 44,
        title: "Bump nokogiri from 1.14.0 to 1.15.0",
        user: OpenStruct.new(login: "dependabot-preview[bot]"),
        head: OpenStruct.new(sha: "d" * 40),
        merged_at: nil,
        mergeable: true
      )
      allow(client).to receive_messages(pull_requests: [ preview_pr ], pull_request: preview_pr)

      described_class.perform_now(project.id)

      expect(client).to have_received(:merge_pull_request)
    end

    it "handles expected merge failures gracefully" do
      allow(client).to receive(:merge_pull_request).and_raise(
        GithubClient::ApiError.new("Merge conflict", status: 409)
      )

      expect { described_class.perform_now(project.id) }.not_to raise_error
    end

    context "when a workflow-permission rejection has no PAT fallback configured" do
      let(:rejection_message) do
        "403 - refusing to allow a GitHub App to create or update workflow " \
          "`.github/workflows/ci.yml` without `workflows` permission " \
          "for token ghs_super_secret_app_token_value"
      end

      before do
        allow(client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new(rejection_message, status: 403)
        )
      end

      it "posts a deduped comment explaining the App needs the workflows permission" do
        described_class.perform_now(project.id)

        expect(client).to have_received(:add_comment) do |repo, number, body|
          expect(repo).to eq(project.full_name)
          expect(number).to eq(42)
          expect(body).to include(described_class::MERGE_PERMISSION_COMMENT_MARKER)
          expect(body).to include("auto-merge blocked")
          expect(body).to include("grant the App the `workflows` permission")
          expect(body).to include("configure a PAT push-fallback")
        end
      end

      it "does not leak the raw GitHub error message or credential details in the comment" do
        described_class.perform_now(project.id)

        expect(client).to have_received(:add_comment) do |_repo, _number, body|
          expect(body).not_to include("ghs_super_secret_app_token_value")
          expect(body).not_to include(rejection_message)
        end
      end

      it "does not post a duplicate comment when one already exists" do
        existing = double(
          body: "#{described_class::MERGE_PERMISSION_COMMENT_MARKER} earlier",
          user: double(login: "paid-bot")
        )
        allow(client).to receive(:recent_issue_comments).and_return([ existing ])

        described_class.perform_now(project.id)

        expect(client).not_to have_received(:add_comment)
      end

      it "ignores a matching marker from a different author" do
        spoof = double(
          body: "#{described_class::MERGE_PERMISSION_COMMENT_MARKER} earlier",
          user: double(login: "someone-else")
        )
        allow(client).to receive(:recent_issue_comments).and_return([ spoof ])

        described_class.perform_now(project.id)

        expect(client).to have_received(:add_comment)
      end

      it "does not post duplicate comments across repeated polling cycles" do
        posted = []
        allow(client).to receive(:add_comment) do |_repo, _number, body|
          posted << body
        end
        allow(client).to receive(:recent_issue_comments) do
          posted.map do |body|
            double(body: body, user: double(login: "paid-bot"))
          end
        end

        3.times { described_class.perform_now(project.id) }

        expect(posted.size).to eq(1)
      end

      it "does not post a comment when fetching recent comments fails" do
        allow(client).to receive(:recent_issue_comments)
          .and_raise(GithubClient::Error, "temporary outage")

        described_class.perform_now(project.id)

        expect(client).not_to have_received(:add_comment)
      end

      it "does not post a comment for a transient non-403 failure" do
        allow(client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new("Merge conflict", status: 409)
        )

        described_class.perform_now(project.id)

        expect(client).not_to have_received(:add_comment)
      end
    end

    context "with a configured PAT fallback" do
      let(:project) { create(:project, :with_github_installation, auto_merge_mode: "dependabot_only") }
      let(:fallback_token) { create(:github_token, :with_workflow_scope, account: project.account) }
      let(:fallback_client) { instance_double(GithubClient) }

      before do
        project.update!(git_push_pat_fallback_enabled: true, git_push_fallback_token: fallback_token)
        allow(Github::AppInstallation).to receive(:token_for).and_return("ghs_app_token")
        allow(GithubClient).to receive(:new).and_return(client, fallback_client)
        allow(fallback_client).to receive_messages(
          pull_requests: [ dependabot_pr ],
          pull_request: dependabot_pr,
          check_runs_for_ref: green_checks,
          workflow_runs_for_sha: [ { id: 1, workflow_id: 1, name: "CI", status: "completed", conclusion: "success", head_sha: "d" * 40 } ],
          combined_status: { state: "success", total_count: 1 },
          recent_issue_comments: [],
          pull_request_ci_context: { head: "d" * 40, base: "b" * 40, base_ref: "main", default_branch: "main", default_sha: "b" * 40 },
          file_content: '{"mode":"disabled"}',
          full_verification_runs: []
        )
        allow(fallback_client).to receive(:merge_pull_request)
        allow(fallback_client).to receive(:add_labels_to_issue)
        allow(fallback_client).to receive(:add_comment)
      end

      it "retries workflow-permission merge failures with the fallback client" do
        allow(client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new(
            "refusing to allow a GitHub App to create or update workflow `.github/workflows/ci.yml` without `workflows` permission",
            status: 403
          )
        )

        described_class.perform_now(project.id)

        expect(fallback_client).to have_received(:merge_pull_request).with(
          project.full_name, 42,
          merge_method: project.merge_method,
          expected_head_sha: "d" * 40
        )
        expect(fallback_client).to have_received(:add_labels_to_issue).with(
          project.full_name, 42, [ "paid-auto-merged-dependabot" ]
        )
        expect(fallback_client).to have_received(:add_comment)
      end

      it "handles terminal fallback merge rejection without raising" do
        rejection = "refusing to allow a GitHub App to create or update workflow `.github/workflows/ci.yml` without `workflows` permission"
        allow(client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new(rejection, status: 403)
        )
        allow(fallback_client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new(rejection, status: 403)
        )

        expect { described_class.perform_now(project.id) }.not_to raise_error
      end

      it "records terminal fallback merge rejection on the synced PR row" do
        issue
        rejection = "refusing to allow a GitHub App to create or update workflow `.github/workflows/ci.yml` without `workflows` permission"
        allow(client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new(rejection, status: 403)
        )
        allow(fallback_client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new(rejection, status: 403)
        )

        described_class.perform_now(project.id)

        expect(issue.reload).to be_merge_permission_rejected
        expect(issue.merge_permission_rejection_reason).to eq(rejection)
        expect(project.auto_merge_attempts.recent.first).to have_attributes(
          issue: issue,
          status: "blocked",
          reason_code: AutoMergeAttempts::Record::REASON_MISSING_WORKFLOWS_PERMISSION,
          credential_mode: "pat_fallback"
        )
      end

      it "posts a comment noting the PAT fallback also failed, distinct from the not-configured wording" do
        rejection = "refusing to allow a GitHub App to create or update workflow `.github/workflows/ci.yml` without `workflows` permission"
        allow(client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new(rejection, status: 403)
        )
        allow(fallback_client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new(rejection, status: 403)
        )

        described_class.perform_now(project.id)

        expect(client).to have_received(:add_comment) do |_repo, _number, body|
          expect(body).to include(described_class::MERGE_PERMISSION_COMMENT_MARKER)
          expect(body).to include("PAT push-fallback credential also could not merge")
          expect(body).not_to include("grant the App the `workflows` permission")
          expect(body).not_to include(rejection)
        end
      end

      it "does not post a duplicate comment on a repeated evaluation" do
        rejection = "refusing to allow a GitHub App to create or update workflow `.github/workflows/ci.yml` without `workflows` permission"
        allow(client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new(rejection, status: 403)
        )
        allow(fallback_client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new(rejection, status: 403)
        )
        posted = []
        allow(client).to receive(:add_comment) { |_repo, _number, body| posted << body }
        allow(client).to receive(:recent_issue_comments) do
          posted.map { |body| double(body: body, user: double(login: Github::AppRegistry.bot_login)) }
        end

        2.times { described_class.perform_now(project.id) }

        expect(posted.size).to eq(1)
      end

      it "skips merge attempts while a permission rejection is cooling down" do
        issue.update!(
          merge_permission_rejected_at: 1.hour.ago,
          merge_permission_rejection_reason: "missing workflows permission"
        )

        described_class.perform_now(project.id)

        expect(client).not_to have_received(:check_runs_for_ref)
        expect(client).not_to have_received(:merge_pull_request)
        expect(fallback_client).not_to have_received(:merge_pull_request)
      end

      it "does not persist duplicate cooldown skip rows on repeated evaluations" do
        issue.update!(
          merge_permission_rejected_at: 1.hour.ago,
          merge_permission_rejection_reason: "missing workflows permission"
        )

        2.times { described_class.perform_now(project.id) }

        expect(issue.auto_merge_attempts.where(
          status: "skipped",
          reason_code: AutoMergeAttempts::Record::REASON_MERGE_PERMISSION_COOLDOWN
        ).count).to eq(1)
      end

      it "clears stale permission rejection after a successful fallback merge" do
        issue.update!(
          merge_permission_rejected_at: 7.hours.ago,
          merge_permission_rejection_reason: "missing workflows permission"
        )
        allow(client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new(
            "refusing to allow a GitHub App to create or update workflow `.github/workflows/ci.yml` without `workflows` permission",
            status: 403
          )
        )

        described_class.perform_now(project.id)

        expect(issue.reload).not_to be_merge_permission_rejected
      end

      it "does not use the fallback client for non-permission API failures" do
        allow(client).to receive(:merge_pull_request).and_raise(
          GithubClient::ApiError.new(
            "server error mentioning `.github/workflows/ci.yml` without `workflows` permission",
            status: 500
          )
        )

        expect { described_class.perform_now(project.id) }.to raise_error(GithubClient::ApiError)
        expect(fallback_client).not_to have_received(:merge_pull_request)
      end
    end

    it "skips when project is not found" do
      result = described_class.perform_now(999_999)

      expect(result).to be_nil
      expect(client).not_to have_received(:merge_pull_request)
    end

    it "treats skipped/neutral check conclusions as passing" do
      allow(client).to receive(:check_runs_for_ref).and_return([
        { conclusion: "success", name: "ci" },
        { conclusion: "skipped", name: "optional-check" },
        { conclusion: "neutral", name: "info-check" }
      ])

      described_class.perform_now(project.id)

      expect(client).to have_received(:merge_pull_request)
    end

    it "merges when no CI checks exist and combined status is success" do
      allow(client).to receive_messages(check_runs_for_ref: [], combined_status: { state: "success", total_count: 1 })

      described_class.perform_now(project.id)

      expect(client).to have_received(:combined_status)
      expect(client).to have_received(:merge_pull_request)
    end

    it "merges when no CI checks or statuses exist (no CI configured)" do
      allow(client).to receive_messages(check_runs_for_ref: [], combined_status: { state: "pending", total_count: 0 })

      described_class.perform_now(project.id)

      expect(client).to have_received(:combined_status)
      expect(client).to have_received(:merge_pull_request)
    end

    it "skips when no CI checks exist but combined status is pending with statuses" do
      allow(client).to receive_messages(check_runs_for_ref: [], combined_status: { state: "pending", total_count: 2 })

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "skips when no CI checks exist and combined status is failure" do
      allow(client).to receive_messages(check_runs_for_ref: [], combined_status: { state: "failure", total_count: 1 })

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "skips when no CI checks exist and combined status is error" do
      allow(client).to receive_messages(check_runs_for_ref: [], combined_status: { state: "error", total_count: 1 })

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "merges when mode is all" do
      project.update!(auto_merge_mode: "all")

      described_class.perform_now(project.id)

      expect(client).to have_received(:merge_pull_request)
    end

    it "merges via workflow_runs when check_runs is forbidden and workflow runs are green" do
      allow(client).to receive(:check_runs_for_ref).and_raise(
        GithubClient::ApiError.new("Resource not accessible by personal access token", status: 403)
      )
      allow(client).to receive(:workflow_runs_for_sha).and_return([
        { conclusion: "success", name: "ci.yml" }
      ])

      described_class.perform_now(project.id)

      expect(client).to have_received(:workflow_runs_for_sha).with(project.full_name, dependabot_pr.head.sha)
      expect(client).to have_received(:merge_pull_request)
    end

    it "skips via workflow_runs when check_runs is forbidden and any workflow run failed" do
      allow(client).to receive(:check_runs_for_ref).and_raise(
        GithubClient::ApiError.new("Forbidden", status: 403)
      )
      allow(client).to receive(:workflow_runs_for_sha).and_return([
        { conclusion: "success", name: "lint.yml" },
        { conclusion: "failure", name: "test.yml" }
      ])

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "skips when check_runs is forbidden, workflow runs are green, and commit statuses fail" do
      allow(client).to receive(:check_runs_for_ref).and_raise(
        GithubClient::ApiError.new("Forbidden", status: 403)
      )
      allow(client).to receive_messages(
        workflow_runs_for_sha: [
          { conclusion: "success", name: "lint.yml" },
          { conclusion: "success", name: "test.yml" }
        ],
        combined_status: { state: "failure", total_count: 1 }
      )

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "skips via workflow_runs when check_runs is forbidden and a workflow run is still in progress" do
      allow(client).to receive(:check_runs_for_ref).and_raise(
        GithubClient::ApiError.new("Forbidden", status: 403)
      )
      allow(client).to receive(:workflow_runs_for_sha).and_return([
        { conclusion: "success", name: "lint.yml", status: "completed" },
        { conclusion: nil, name: "test.yml", status: "in_progress" }
      ])

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "falls through to combined status when check_runs is forbidden and workflow_runs is empty" do
      allow(client).to receive(:check_runs_for_ref).and_raise(
        GithubClient::ApiError.new("Forbidden", status: 403)
      )
      allow(client).to receive_messages(workflow_runs_for_sha: [], combined_status: { state: "success", total_count: 1 })

      described_class.perform_now(project.id)

      expect(client).to have_received(:merge_pull_request)
    end

    it "skips when check_runs is forbidden, workflow_runs is empty, and combined_status reports no contexts" do
      # Safety regression test: previously this case would merge by treating
      # "pending + 0 contexts" as "no CI configured", even though the Checks
      # API was forbidden so we never confirmed the absence of check runs.
      allow(client).to receive(:check_runs_for_ref).and_raise(
        GithubClient::ApiError.new("Forbidden", status: 403)
      )
      allow(client).to receive_messages(workflow_runs_for_sha: [], combined_status: { state: "pending", total_count: 0 })

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "skips when check_runs is forbidden and combined_status reports a non-success state" do
      allow(client).to receive(:check_runs_for_ref).and_raise(
        GithubClient::ApiError.new("Forbidden", status: 403)
      )
      allow(client).to receive_messages(workflow_runs_for_sha: [], combined_status: { state: "pending", total_count: 2 })

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "skips when both check_runs and workflow_runs are forbidden and no statuses are configured" do
      allow(client).to receive(:check_runs_for_ref).and_raise(
        GithubClient::ApiError.new("Forbidden", status: 403)
      )
      allow(client).to receive(:workflow_runs_for_sha).and_raise(
        GithubClient::ApiError.new("Forbidden", status: 403)
      )
      allow(client).to receive(:combined_status).and_return(state: "pending", total_count: 0)

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "skips when both check_runs and workflow_runs are forbidden despite a successful combined status" do
      allow(client).to receive(:check_runs_for_ref).and_raise(
        GithubClient::ApiError.new("Forbidden", status: 403)
      )
      allow(client).to receive(:workflow_runs_for_sha).and_raise(
        GithubClient::ApiError.new("Forbidden", status: 403)
      )
      allow(client).to receive(:combined_status).and_return(state: "success", total_count: 1)

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "skips when check_runs fails with a non-403 error" do
      allow(client).to receive(:check_runs_for_ref).and_raise(
        GithubClient::Error.new("Network timeout")
      )

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "raises when check_runs fails with a server error" do
      allow(client).to receive(:check_runs_for_ref).and_raise(
        GithubClient::ApiError.new("Internal Server Error", status: 500)
      )

      expect { described_class.perform_now(project.id) }.to raise_error(GithubClient::ApiError)
    end
  end

  def dependabot_pr_with_label(label)
    OpenStruct.new(
      number: 42,
      title: "Bump rails from 7.0.0 to 7.1.0",
      user: OpenStruct.new(login: "dependabot[bot]"),
      head: OpenStruct.new(sha: "d" * 40),
      merged_at: nil,
      mergeable: true,
      labels: [ OpenStruct.new(name: label) ]
    )
  end
end
