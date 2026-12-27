# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe AutoReleaseEvaluationJob do
  let(:project) { create(:project, auto_release_granularity: "all") }
  let(:client) { instance_double(GithubClient) }
  let!(:issue) { create(:issue, :pull_request, project: project, github_number: 100) }

  let(:pr_data) do
    OpenStruct.new(
      number: 100,
      title: "chore(main): release 1.1.0",
      user: OpenStruct.new(login: "github-actions[bot]"),
      labels: [ OpenStruct.new(name: "autorelease: pending") ],
      head: OpenStruct.new(sha: "abc123"),
      merged_at: nil
    )
  end

  let(:manifest_content) do
    OpenStruct.new(content: Base64.encode64('{ ".": "1.0.0" }'))
  end

  let(:green_checks) do
    [ { conclusion: "success", name: "ci" } ]
  end

  before do
    allow(GithubClient).to receive(:new).and_return(client)
    allow(client).to receive_messages(
      pull_requests: [ pr_data ],
      pull_request: pr_data,
      contents: manifest_content,
      check_runs_for_ref: green_checks,
      workflow_runs_for_sha: [ { id: 1, workflow_id: 1, name: "CI", status: "completed", conclusion: "success", head_sha: "abc123" } ],
      combined_status: { state: "success", total_count: 1 }
    )
    allow(client).to receive(:merge_pull_request)
    allow(client).to receive(:add_labels_to_issue)
    allow(client).to receive(:add_comment)
    allow(Projects::EnsureStandardLabels).to receive(:call_best_effort)
  end

  # @spec STAGED-CI-003
  it "rechecks staged evidence at the final release merge boundary" do
    project.update!(review_settings: { "ci_stages" => { "ready_checks" => [ "Ready CI" ] } })
    pr_data.draft = false
    allow(client).to receive(:check_runs_for_ref).and_return([])
    result = OpenStruct.new(pr_number: 100)
    described_class.new.send(:merge_release_pr, client, project, result)
    expect(client).not_to have_received(:merge_pull_request)
  end

  describe "#perform" do
    # @spec AUTO-MERGE-012
    it "does not merge a release PR with an internal technical stop" do
      issue.update!(technical_merge_blockers: [ { "key" => "release", "reason" => "Release verification failed" } ])

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
      expect(client).not_to have_received(:add_labels_to_issue)
      expect(project.auto_merge_attempts.last.reason_code).to eq("technical_merge_blocked")
    end

    it "merges a release PR when all conditions are met" do
      described_class.perform_now(project.id)

      expect(client).to have_received(:merge_pull_request).with(
        project.full_name, 100, merge_method: project.merge_method
      )
      expect(client).to have_received(:add_labels_to_issue).with(
        project.full_name, 100, [ "paid-auto-released" ]
      )
      expect(client).to have_received(:add_comment)
      expect(project.auto_merge_attempts.recent.first).to have_attributes(
        issue: issue,
        actor_path: AutoMergeAttempts::Record::ACTOR_AUTO_RELEASE,
        status: "merged",
        credential_mode: "pat"
      )
    end

    # @spec AUTO-MERGE-014
    it "does not merge when green check runs conceal approval-waiting workflows" do
      allow(client).to receive(:workflow_runs_for_sha).with(project.full_name, "abc123").and_return([
        { id: 11, workflow_id: 1, name: "CI", status: "completed", conclusion: "action_required", head_sha: "abc123" }
      ])

      described_class.perform_now(project.id)

      expect(client).to have_received(:workflow_runs_for_sha).with(project.full_name, "abc123")
      expect(client).not_to have_received(:merge_pull_request)
      expect(project.auto_merge_attempts.recent.first).to have_attributes(
        status: "skipped", reason_code: AutoMergeAttempt::REASON_CHECKS_NOT_GREEN
      )
    end

    # @spec AUTO-MERGE-014
    it "does not merge when empty check runs conceal an approval-waiting workflow" do
      allow(client).to receive(:check_runs_for_ref).and_return([])
      allow(client).to receive(:workflow_runs_for_sha).with(project.full_name, "abc123").and_return([
        { id: 11, workflow_id: 1, name: "CI", status: "completed", conclusion: "action_required", head_sha: "abc123" }
      ])

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    # @spec AUTO-MERGE-014
    it "merges when successful third-party checks have no Actions workflow runs" do
      allow(client).to receive(:workflow_runs_for_sha).with(project.full_name, "abc123").and_return([])

      described_class.perform_now(project.id)

      expect(client).to have_received(:merge_pull_request)
    end

    # @spec AUTO-MERGE-014
    it "does not merge when the Actions inventory is unavailable" do
      allow(client).to receive(:workflow_runs_for_sha).with(project.full_name, "abc123")
        .and_raise(GithubClient::Error, "Actions inventory unavailable")

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    # @spec AUTO-MERGE-014
    it "does not merge when empty checks have a forbidden Actions inventory" do
      allow(client).to receive_messages(
        check_runs_for_ref: [],
        combined_status: { state: "pending", total_count: 0 }
      )
      allow(client).to receive(:workflow_runs_for_sha).with(project.full_name, "abc123")
        .and_raise(GithubClient::ApiError.new("Actions inventory forbidden", status: 403))

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
      expect(project.auto_merge_attempts.recent.first).to have_attributes(
        status: "skipped", reason_code: AutoMergeAttempt::REASON_CHECKS_NOT_GREEN
      )
    end

    # @spec AUTO-MERGE-014
    it "does not merge when a workflow run failed despite green check runs" do
      allow(client).to receive(:workflow_runs_for_sha).with(project.full_name, "abc123").and_return([
        { id: 12, workflow_id: 1, name: "Security", status: "completed", conclusion: "failure", head_sha: "abc123" }
      ])

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    # @spec AUTOMATION-PHASES-002 @spec AUTOMATION-PHASES-016
    it "does not merge when the release phase is disabled but auto-release remains enabled" do
      FeatureFlags.enable!(:automation_phases, project:)
      project.update!(automation_phase_settings: {
        "phases" => { "release_deployment" => false }, "release" => true, "deployment" => false
      })

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    # @spec AUTOMATION-PHASES-016
    it "does not merge when the release control is disabled" do
      FeatureFlags.enable!(:automation_phases, project:)
      project.update!(automation_phase_settings: {
        "phases" => { "release_deployment" => true }, "release" => false, "deployment" => false
      })

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    # @spec GH-LABELS-001
    it "syncs the standard label catalog before applying the auto-released label" do
      described_class.perform_now(project.id)

      expect(Projects::EnsureStandardLabels).to have_received(:call_best_effort).with(project: project)
    end

    it "skips when project has auto_release_granularity off" do
      project.update!(auto_release_granularity: "off")

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "merges when project auto-release is off but the PR has trusted activation" do
      project.update!(auto_release_granularity: "off")
      allow(Automation::FeatureActivation).to receive(:pull_request_feature_enabled?)
        .with(project:, pull_request: issue, feature: "auto_release").and_return(true)

      described_class.perform_now(project.id)

      expect(client).to have_received(:merge_pull_request)
    end

    it "skips when bump type exceeds granularity (minor bump with patch_only)" do
      project.update!(auto_release_granularity: "patch_only")

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
      expect(project.auto_merge_attempts.recent.first).to have_attributes(
        status: "skipped",
        reason_code: AutoMergeAttempts::Record::REASON_GRANULARITY_MISMATCH
      )
    end

    it "merges patch bumps with patch_only granularity" do
      project.update!(auto_release_granularity: "patch_only")
      pr_data_patch = OpenStruct.new(
        number: 100,
        title: "chore(main): release 1.0.1",
        user: OpenStruct.new(login: "github-actions[bot]"),
        labels: [ OpenStruct.new(name: "autorelease: pending") ],
        head: OpenStruct.new(sha: "abc123"),
        merged_at: nil
      )
      allow(client).to receive_messages(pull_requests: [ pr_data_patch ], pull_request: pr_data_patch)

      described_class.perform_now(project.id)

      expect(client).to have_received(:merge_pull_request)
    end

    it "skips when CI checks are not green" do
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

    it "does not persist duplicate skip rows on repeated evaluations with the same blocker" do
      allow(client).to receive(:check_runs_for_ref).and_return(
        [ { conclusion: "failure", name: "ci" } ]
      )

      2.times { described_class.perform_now(project.id) }

      expect(project.auto_merge_attempts.where(
        issue: issue,
        status: "skipped",
        reason_code: AutoMergeAttempts::Record::REASON_CHECKS_NOT_GREEN
      ).count).to eq(1)
    end

    it "skips when CI checks are pending (no conclusion)" do
      allow(client).to receive(:check_runs_for_ref).and_return(
        [ { conclusion: nil, name: "ci" } ]
      )

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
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

    it "merges via workflow_runs when check_runs is forbidden and workflow runs are green" do
      allow(client).to receive(:check_runs_for_ref).and_raise(
        GithubClient::ApiError.new("Resource not accessible by personal access token", status: 403)
      )
      allow(client).to receive(:workflow_runs_for_sha).and_return([
        { conclusion: "success", name: "ci.yml" }
      ])

      described_class.perform_now(project.id)

      expect(client).to have_received(:workflow_runs_for_sha).with(project.full_name, pr_data.head.sha)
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

    it "skips when no release PR is found" do
      allow(client).to receive(:pull_requests).and_return([])

      described_class.perform_now(project.id)

      expect(client).not_to have_received(:merge_pull_request)
    end

    it "accepts a specific pr_number parameter" do
      described_class.perform_now(project.id, pr_number: 100)

      expect(client).to have_received(:pull_request).with(project.full_name, 100)
      expect(client).to have_received(:merge_pull_request)
    end

    it "warns and skips when manifest lookup returns a non-file response" do
      allow(client).to receive(:contents).and_return([])
      allow(Rails.logger).to receive(:warn)

      described_class.perform_now(project.id)

      expect(Rails.logger).to have_received(:warn).with(
        hash_including(
          message: "auto_release.fetch_version_failed",
          project_id: project.id,
          response_class: "Array"
        )
      )
      expect(client).not_to have_received(:merge_pull_request)
    end

    it "handles expected merge failures gracefully" do
      allow(client).to receive(:merge_pull_request).and_raise(
        GithubClient::ApiError.new("Merge conflict", status: 409)
      )

      expect { described_class.perform_now(project.id) }.not_to raise_error
      expect(project.auto_merge_attempts.recent.first).to have_attributes(
        status: "failed",
        reason_code: AutoMergeAttempts::Record::REASON_EXPECTED_MERGE_FAILURE
      )
    end

    context "with granularity matrix" do
      {
        "all" => { major: true, minor: true, patch: true },
        "major_only" => { major: true, minor: true, patch: true },
        "minor_only" => { major: false, minor: true, patch: true },
        "patch_only" => { major: false, minor: false, patch: true },
        "off" => { major: false, minor: false, patch: false }
      }.each do |granularity, bumps|
        bumps.each do |bump_type, should_merge|
          it "#{should_merge ? 'merges' : 'skips'} #{bump_type} bump with #{granularity} granularity" do
            project.update!(auto_release_granularity: granularity)

            version_map = { major: "2.0.0", minor: "1.1.0", patch: "1.0.1" }
            new_version = version_map[bump_type]

            pr = OpenStruct.new(
              number: 100,
              title: "chore(main): release #{new_version}",
              user: OpenStruct.new(login: "github-actions[bot]"),
              labels: [ OpenStruct.new(name: "autorelease: pending") ],
              head: OpenStruct.new(sha: "abc123"),
              merged_at: nil
            )
            allow(client).to receive_messages(pull_requests: [ pr ], pull_request: pr)

            described_class.perform_now(project.id)

            if should_merge
              expect(client).to have_received(:merge_pull_request)
            else
              expect(client).not_to have_received(:merge_pull_request)
            end
          end
        end
      end
    end
  end
end
