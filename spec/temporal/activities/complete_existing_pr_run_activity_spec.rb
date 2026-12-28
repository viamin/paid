# frozen_string_literal: true

require "ostruct"
require "rails_helper"

RSpec.describe Activities::CompleteExistingPrRunActivity do
  # @spec TEST-SUITE-011, TEST-SUITE-017
  include_context "with stable project"

  before { configure_llm_routing(project: project)
    allow(GithubClient).to receive(:new).and_return(github_client)
    allow(github_client).to receive(:pull_request)
      .with(project.full_name, 42)
      .and_return(pr_data)
    allow(github_client).to receive(:pull_request_ref_oids) do
      { base: "base-branch-sha", head: agent_run.result_commit_sha }
    end
    allow(github_client).to receive(:tree_blobs).and_return({})
    allow(github_client).to receive(:add_comment)
    allow(github_client).to receive(:add_labels_to_issue)
    allow(github_client).to receive(:remove_label_from_issue)
    allow(github_client).to receive(:update_pull_request)
    allow(github_client).to receive(:issue).with(project.full_name, 42).and_return(
      OpenStruct.new(
        id: 4242,
        number: 42,
        title: "PR title",
        body: "PR body",
        state: "open",
        labels: [],
        pull_request: OpenStruct.new(html_url: "https://github.com/#{project.full_name}/pull/42"),
        user: OpenStruct.new(login: "viamin"),
        created_at: Time.zone.parse("2026-04-14 00:00:00 UTC"),
        updated_at: Time.zone.parse("2026-04-14 00:01:00 UTC")
      )
    )
   }

  let(:issue) { create(:issue, :pull_request, project: project) }
  let(:agent_run) do
    create(:agent_run, :running, project: project, issue: issue,
      source_pull_request_number: 42,
      custom_prompt: "Fix review comments",
      base_commit_sha: "def123def456789012345678901234567890abcd",
      result_commit_sha: "abc123def456789012345678901234567890abcd")
  end
  let(:activity) { described_class.new }
  let(:github_client) { instance_double(GithubClient) }
  let(:pr_head) { double("pr_head", ref: "fix-branch") } # rubocop:disable RSpec/VerifiedDoubles
  let(:pr_data) { double("pr_data", number: 42, html_url: "https://github.com/#{project.full_name}/pull/42", head: pr_head, base: double("pr_base", sha: "base-branch-sha"), body: "## Summary\n\nExisting draft body") } # rubocop:disable RSpec/VerifiedDoubles
  let(:summary_response) do
    instance_double(
      AgentHarness::Response,
      success?: true,
      output: "## Summary\n\n- Tightened provider validation.",
      tokens: true,
      input_tokens: 120,
      output_tokens: 30,
      model: "claude-sonnet-4-6"
    )
  end
  let(:summary_comparison) do
    {
      commits: [
        { sha: agent_run.result_commit_sha, message: "fix: tighten provider validation" }
      ],
      files: [
        { filename: "app/models/provider.rb", status: "modified", additions: 3, deletions: 1, patch: "@@ changed" }
      ]
    }
  end
  let(:summary_base_sha) { agent_run.external_metadata["pre_run_head_sha"] }

  def stub_empty_repair(source, disposition:)
    allow(github_client).to receive(:pull_request_ref_oids)
      .with(project.full_name, issue.github_number, named_base: true)
      .and_return({ base: "a" * 40, head: "b" * 40 })
    allow(github_client).to receive(:detailed_pull_request_files)
      .with(project.full_name, issue.github_number, base_sha: "a" * 40, head_sha: "b" * 40)
      .and_return([])
    allow(PartialCloseouts::Assessment).to receive(:call).with(source)
      .and_return(instance_double(PartialCloseouts::Assessment::Result, assessment: {}))
    allow(PartialCloseouts::SourceClosureDisposition).to receive(:call).and_return("disposition" => disposition)
  end


  describe "#execute" do
    it "marks the agent run as completed with existing PR details" do
      activity.execute(agent_run_id: agent_run.id)

      agent_run.reload
      expect(agent_run.status).to eq("completed")
      expect(agent_run.pull_request_url).to eq("https://github.com/#{project.full_name}/pull/42")
      expect(agent_run.pull_request_number).to eq(42)
    end

    it "publishes a withdrawn empty-repair outcome without completing the source issue" do # @spec FOCUSED-RUN-008
      source = create(:issue, project: project)
      issue.update!(parent_issue: source)
      project.effective_owner.add_role(:owner, project.account)
      stub_empty_repair(source, disposition: "track")

      activity.execute(agent_run_id: agent_run.id)

      expect(agent_run.reload.reconciliation.fetch("empty_repair_reconciliation")).to include(
        "outcome" => "withdrawn", "base_sha" => "a" * 40, "head_sha" => "b" * 40
      )
      expect(source.reload.paid_state).not_to eq("completed")
      expect(PullRequests::TechnicalMergeBlockers.entries(issue.reload)).to contain_exactly(
        hash_including(
          "key" => "empty_repair_withdrawn", "head_sha" => "b" * 40,
          "owner_issue_id" => source.id, "owner_issue_number" => source.github_number,
          "release_condition" => "Complete and verify the source issue acceptance criteria on this PR head."
        )
      )
      expect(github_client).to have_received(:update_pull_request).with(
        project.full_name, pr_data.number,
        **{ body: a_string_including("## Delivery closeout", "Repair withdrawn", "Tracks ##{source.github_number}") }
      )
    end

    it "publishes represented source acceptance after reconciling an empty repair" do # @spec FOCUSED-RUN-008
      source = create(:issue, project: project)
      issue.update!(parent_issue: source)
      stub_empty_repair(source, disposition: "close")

      activity.execute(agent_run_id: agent_run.id)

      expect(github_client).to have_received(:update_pull_request).with(
        project.full_name, pr_data.number,
        **{ body: a_string_including("## Delivery closeout", "already represented", "Closes ##{source.github_number}") }
      )
    end

    it "releases a withdrawn repair blocker after a later repair restores the diff" do # @spec FOCUSED-RUN-008
      source = create(:issue, project: project)
      issue.update!(parent_issue: source)
      project.effective_owner.add_role(:owner, project.account)
      PullRequests::TechnicalMergeBlockers.record!(
        issue:, actor: project.effective_owner, key: "empty_repair_withdrawn", head_sha: "a" * 40,
        reason: "The repair is empty while source acceptance remains unmet.", owner_issue_id: source.id,
        release_condition: "Complete and verify the source issue acceptance criteria on this PR head."
      )
      allow(github_client).to receive(:pull_request_ref_oids)
        .with(project.full_name, issue.github_number, named_base: true)
        .and_return({ base: "a" * 40, head: "b" * 40 })
      allow(github_client).to receive(:detailed_pull_request_files)
        .with(project.full_name, issue.github_number, base_sha: "a" * 40, head_sha: "b" * 40)
        .and_return([ { filename: "app/services/repair.rb" } ])

      activity.execute(agent_run_id: agent_run.id)

      expect(PullRequests::TechnicalMergeBlockers.entries(issue.reload)).to be_empty
      expect(project.account.account_activity_events.last.metadata).to include("head_sha" => "b" * 40)
    end

    it "skips empty-repair reconciliation when its remaining budget is too small" do # @spec FOCUSED-RUN-008
      allow(activity).to receive(:bounded_request_budget).and_return(0)

      activity.execute(agent_run_id: agent_run.id)

      expect(github_client).not_to have_received(:pull_request_ref_oids)
        .with(project.full_name, issue.github_number, named_base: true)
    end

    it "continues post-completion work when empty-repair reconciliation fails" do # @spec FOCUSED-RUN-008
      source = create(:issue, project: project)
      issue.update!(parent_issue: source)
      allow(github_client).to receive(:pull_request_ref_oids)
        .with(project.full_name, issue.github_number, named_base: true)
        .and_return({ base: "a" * 40, head: "b" * 40 })
      allow(github_client).to receive(:detailed_pull_request_files).and_raise(StandardError, "unexpected failure")

      expect { activity.execute(agent_run_id: agent_run.id) }
        .to have_enqueued_job(ProcessRunQueueJob)
      expect(agent_run.reload.status).to eq("completed")
      expect(agent_run.reconciliation).not_to have_key("empty_repair_reconciliation")
    end

    it "does not add an update comment by default" do
      agent_run.log!("stdout", "Fixed the login validation bug by updating the form handler.")

      expect(github_client).not_to receive(:compare_summary)
      expect(github_client).not_to receive(:add_comment)

      activity.execute(agent_run_id: agent_run.id)
    end

    # @spec LID-RUNS-003
    it "does not spam a coherence soft-block followup comment (#3272)" do
      agent_run.update!(
        external_metadata: {
          "pre_run_head_sha" => "fedcba9876543210012345678901234567890abc",
          "lid_coherence" => {
            "status" => "failed",
            "summary_line" => "Coherence soft-block: 1 reverse orphan."
          }
        }
      )

      expect(github_client).not_to receive(:compare_summary)
      expect(github_client).not_to receive(:add_comment)

      activity.execute(agent_run_id: agent_run.id)
    end

    it "adds a generated summary comment when summary comments are enabled" do
      enable_summary_comments
      allow(TokenUsageTracker).to receive(:track).and_call_original

      expect(github_client).to receive(:add_comment)
        .with(project.full_name, 42,
          "#{described_class::COMMENT_MARKER}\n#{described_class::SUMMARY_PREFIX}\n\n## Summary\n\n- Tightened provider validation.")

      activity.execute(agent_run_id: agent_run.id)

      usage = agent_run.token_usages.last
      expect(usage.request_type).to eq("agent")
      expect(usage.metadata).to include("operation" => "agent_update_summary")
      expect(TokenUsageTracker).to have_received(:track).with(
        tracked_run: agent_run,
        usage: hash_including(metadata: { operation: "agent_update_summary" }),
        enforce_guardrails: false
      )
    end

    it "accepts an in-scope repair and reports separate base-import and repair evidence" do # @spec AUTO-MERGE-010
      agent_run.update!(focus: "merge_conflict", external_metadata: {
        "pre_run_head_sha" => "fedcba9876543210012345678901234567890abc"
      })
      allow_conflict_repair_comparisons(base_files: [ "docs/base.md" ], result_files: [ "docs/base.md", "app/models/provider.rb" ])
      allow_scope_assessment(approved: true, base_paths: [ "docs/base.md" ], repair_paths: [ "app/models/provider.rb" ])

      expect(github_client).to receive(:add_comment) do |_repository, _number, body|
        expect(body).to include(
          "## Automatic conflict repair",
          "automatic rebase against the base branch found conflicts",
          "Compare the repair range on GitHub",
          "classified 1 base-import path and 1 repair-authored path",
          "repair was accepted as in scope",
          "freshness check classifies the range as content-preserving"
        )
      end

      activity.execute(agent_run_id: agent_run.id)
    end

    it "persists distinct base-import and repair-authored evidence" do # @spec AUTO-MERGE-010
      agent_run.update!(focus: "merge_conflict", external_metadata: {
        "pre_run_head_sha" => "fedcba9876543210012345678901234567890abc"
      })
      allow_conflict_repair_comparisons(base_files: [ "docs/base.md" ], result_files: [ "docs/base.md", "app/models/provider.rb" ])
      allow_scope_assessment(approved: true, base_paths: [ "docs/base.md" ], repair_paths: [ "app/models/provider.rb" ])

      activity.execute(agent_run_id: agent_run.id)

      expect(agent_run.reload.external_metadata.fetch("conflict_repair_scope_assessment")).to include(
        "status" => "approved",
        "base_imported_paths" => [ "docs/base.md" ],
        "repair_authored_paths" => [ "app/models/provider.rb" ]
      )
    end

    it "rejects unrelated tooling changes before accepting the pushed repair" do # @spec AUTO-MERGE-010
      agent_run.update!(focus: "merge_conflict", external_metadata: { "pre_run_head_sha" => "pre-run-sha" })
      allow_conflict_repair_comparisons(base_files: [ "docs/base.md" ], result_files: [ "docs/base.md", "Gemfile" ])
      allow_scope_assessment(approved: false, base_paths: [ "docs/base.md" ], repair_paths: [ "Gemfile" ], explanation: "Gemfile is unrelated tooling")

      expect(github_client).to receive(:add_comment) { |_repository, _number, body|
        expect(body).to include("repair was rejected and requires human review")
      }

      expect { activity.execute(agent_run_id: agent_run.id) }
        .to raise_error(Temporalio::Error::ApplicationError, /requires human review/)

      expect(agent_run.reload).to be_running
      expect(agent_run.external_metadata.dig("conflict_repair_scope_assessment", "repair_authored_paths")).to eq([ "Gemfile" ])
    end

    it "fails closed when repair evidence is unavailable" do # @spec AUTO-MERGE-010
      agent_run.update!(focus: "merge_conflict", external_metadata: { "pre_run_head_sha" => "pre-run-sha" })
      allow(github_client).to receive(:compare_summary).and_raise(GithubClient::ApiError.new("unavailable", status: 503))

      expect { activity.execute(agent_run_id: agent_run.id) }
        .to raise_error(Temporalio::Error::ApplicationError, /awaits scope evidence/)

      expect(agent_run.reload.external_metadata.dig("conflict_repair_scope_assessment", "status")).to eq("unavailable")
    end

    describe "current conflict repair refs", :fresh_conflict_refs do
      before do
        agent_run.update!(focus: "merge_conflict", external_metadata: { "pre_run_head_sha" => "pre-run-sha" })
        allow_conflict_repair_comparisons(base_files: [ "docs/base.md" ], result_files: [ "docs/base.md", "app/models/provider.rb" ])
        allow_scope_assessment(approved: true, base_paths: [ "docs/base.md" ], repair_paths: [ "app/models/provider.rb" ])
      end

      # @spec AUTO-MERGE-011
      it "compares against the uncached base instead of stale REST metadata" do
        allow(github_client).to receive(:pull_request_ref_oids)
          .and_return(base: "fresh-base", head: agent_run.result_commit_sha)
        allow(github_client).to receive(:compare_summary)
          .with(project.full_name, "fresh-base", agent_run.result_commit_sha).and_return(files_payload([ "docs/base.md" ]))
        allow(github_client).to receive(:tree_blobs).with(project.full_name, "pre-run-sha")
          .and_return("docs/base.md" => "pre-base", "app/models/provider.rb" => "pre-provider")
        allow(github_client).to receive(:tree_blobs).with(project.full_name, "fresh-base")
          .and_return("docs/base.md" => "base-doc")
        allow(github_client).to receive(:tree_blobs).with(project.full_name, agent_run.result_commit_sha)
          .and_return("docs/base.md" => "base-doc", "app/models/provider.rb" => "repair-provider")

        activity.execute(agent_run_id: agent_run.id)

        expect(github_client).to have_received(:compare_summary).with(project.full_name, "fresh-base", agent_run.result_commit_sha)
        expect(agent_run.reload.external_metadata.dig("conflict_repair_scope_assessment", "integration_base_sha")).to eq("fresh-base")
      end

      # @spec AUTO-MERGE-011
      it "keeps the assessment diagnostics local to each execution on a shared worker" do
        context = instance_double(Temporalio::Activity::Context, info: nil, heartbeat: nil)
        allow(Temporalio::Activity::Context).to receive(:current_or_nil).and_return(context)
        other_issue = create(:issue, :pull_request, project:, github_number: 43)
        other = create(:agent_run, :running, project:, issue: other_issue, source_pull_request_number: 43,
          focus: "merge_conflict", result_commit_sha: "other-head", external_metadata: { "pre_run_head_sha" => "pre-run-sha" })
        allow(github_client).to receive(:pull_request).with(project.full_name, 43).and_return(pr_data)
        allow(github_client).to receive(:pull_request_ref_oids).and_return(
          { base: "base-branch-sha", head: agent_run.result_commit_sha }, { base: nil, head: nil })
        allow(Llm::Request).to receive(:call) do
          expect { activity.execute(agent_run_id: other.id) }
            .to raise_error(an_object_having_attributes(type: "ConflictRepairScopeRejected"))
          approved_request_response(repair_paths: [ "app/models/provider.rb" ])
        end

        activity.execute(agent_run_id: agent_run.id)

        expect(agent_run.agent_run_phases.find_by!(phase_key: "complete_existing_pr_run").metadata)
          .to include("scope_assessment_status" => "approved")
        expect(other.agent_run_phases.find_by!(phase_key: "complete_existing_pr_run").metadata)
          .to include("scope_assessment_status" => "unavailable")
      end

      # @spec AUTO-MERGE-011
      it "uses the base paired with the pushed head after a stale post-push read" do
        allow(github_client).to receive(:pull_request_ref_oids).and_return(
          { base: "old-base", head: "previous-head" },
          { base: "fresh-base", head: agent_run.result_commit_sha })
        allow(github_client).to receive(:compare_summary)
          .with(project.full_name, "fresh-base", agent_run.result_commit_sha).and_return(files_payload([ "docs/base.md" ]))

        activity.execute(agent_run_id: agent_run.id)

        expect(github_client).to have_received(:pull_request_ref_oids).twice
        expect(github_client).to have_received(:compare_summary)
          .with(project.full_name, "fresh-base", agent_run.result_commit_sha)
        expect(agent_run.reload.external_metadata.fetch("conflict_repair_scope_assessment")).to include(
          "status" => "approved", "integration_base_sha" => "fresh-base")
      end

      [ { base: "fresh-base", head: "another-head" }, { base: nil, head: nil } ].each do |refs|
        # @spec AUTO-MERGE-011
        it "fails unavailable without assessment when current refs are #{refs.inspect}" do
          allow(github_client).to receive(:pull_request_ref_oids).and_return(refs)
          expect(github_client).not_to receive(:compare_summary)
          expect(AgentHarness.conductor).not_to receive(:execute_direct)

          expect { activity.execute(agent_run_id: agent_run.id) }
            .to raise_error(an_object_having_attributes(type: "ConflictRepairScopeRejected"))
          expect(agent_run.reload.external_metadata.dig("conflict_repair_scope_assessment", "status")).to eq("unavailable")
          expect(github_client).to have_received(:pull_request_ref_oids).exactly(refs[:head] ? 3 : 1).times
        end
      end

      # @spec AUTO-MERGE-011
      it "fails unavailable when the uncached ref read fails" do
        allow(github_client).to receive(:pull_request_ref_oids).and_raise(GithubClient::ApiError.new("unavailable", status: 503))
        expect(github_client).not_to receive(:compare_summary)
        expect(AgentHarness.conductor).not_to receive(:execute_direct)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(an_object_having_attributes(type: "ConflictRepairScopeRejected"))
        expect(agent_run.reload.external_metadata.dig("conflict_repair_scope_assessment", "status")).to eq("unavailable")
      end
    end

    describe "conflict-repair completion envelope" do # @spec AUTO-MERGE-011
      before do
        agent_run.update!(focus: "merge_conflict", external_metadata: { "pre_run_head_sha" => "pre-run-sha" })
        allow_conflict_repair_comparisons(base_files: [ "docs/base.md" ], result_files: [ "docs/base.md", "Gemfile" ])
      end

      it "persists a typed unavailable stop when PR metadata stalls" do # @spec AUTO-MERGE-011
        agent_run.update!(external_metadata: agent_run.external_metadata.merge("history_marker" => "preserved"))
        allow(activity).to receive(:remaining_activity_seconds).and_return(31.0)
        allow(Timeout).to receive(:timeout).and_call_original
        allow(Timeout).to receive(:timeout)
          .with(16.0, described_class::PullRequestMetadataDeadlineExceeded)
          .and_raise(described_class::PullRequestMetadataDeadlineExceeded)
        expect(github_client).not_to receive(:pull_request)
        expect(github_client).not_to receive(:compare_summary)
        expect(AgentHarness.conductor).not_to receive(:execute_direct)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(an_object_having_attributes(type: "ConflictRepairScopeRejected", non_retryable: true))

        assessment = agent_run.reload.external_metadata.fetch("conflict_repair_scope_assessment")
        expect(assessment).to include(
          "status" => "unavailable",
          "base_sha" => "pre-run-sha",
          "integration_base_sha" => nil,
          "head_sha" => agent_run.result_commit_sha
        )
        expect(agent_run.external_metadata["history_marker"]).to eq("preserved")
        expect(github_client).not_to have_received(:add_comment)
      end

      it "records the finite metadata budget and skipped publication" do # @spec AUTO-MERGE-011
        allow(activity).to receive(:remaining_activity_seconds).and_return(31.0)
        allow(Timeout).to receive(:timeout).and_call_original
        allow(Timeout).to receive(:timeout)
          .with(16.0, described_class::PullRequestMetadataDeadlineExceeded)
          .and_raise(described_class::PullRequestMetadataDeadlineExceeded)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(an_object_having_attributes(type: "ConflictRepairScopeRejected"))

        phase = agent_run.agent_run_phases.find_by(phase_key: "complete_existing_pr_run")
        expect(phase.metadata).to include(
          "pr_metadata_budget_seconds" => 16.0,
          "pr_metadata_elapsed_ms" => kind_of(Numeric),
          "scope_assessment_status" => "unavailable",
          "rejection_publication_skipped" => true
        )
      end

      it "bounds the assessment request by the deadline remaining after the publication reserve" do
        allow(activity).to receive(:remaining_activity_seconds).and_return(20.0)
        allow(Llm::Request).to receive(:call).and_return(approved_request_response)

        activity.execute(agent_run_id: agent_run.id)

        expect(Llm::Request).to have_received(:call)
          .with(prompt: kind_of(String), agent_run: kind_of(AgentRun),
            timeout: 20.0 - described_class::PUBLICATION_RESERVE_SECONDS)
      end

      it "deducts comparison-read time before admitting the assessment request" do # @spec AUTO-MERGE-011
        remaining = 30.0
        allow(activity).to receive(:remaining_activity_seconds) { remaining }
        allow(github_client).to receive(:compare_summary) do |_repository, _base_sha, head_sha|
          remaining -= 4.0
          head_sha == pr_data.base.sha ? files_payload([ "docs/base.md" ]) : files_payload([ "docs/base.md", "Gemfile" ])
        end
        allow(Llm::Request).to receive(:call).and_return(approved_request_response)

        activity.execute(agent_run_id: agent_run.id)

        expect(Llm::Request).to have_received(:call)
          .with(prompt: kind_of(String), agent_run: kind_of(AgentRun),
            timeout: be <= 11.0)
      end

      it "bounds comparison reads by the assessment budget and fails closed" do # @spec AUTO-MERGE-011
        allow(activity).to receive(:remaining_activity_seconds)
          .and_return(described_class::PUBLICATION_RESERVE_SECONDS + 1.0)
        allow(Timeout).to receive(:timeout).and_call_original
        allow(Timeout).to receive(:timeout)
          .with(1.0, described_class::ComparisonDeadlineExceeded)
          .and_raise(described_class::ComparisonDeadlineExceeded)
        expect(github_client).not_to receive(:compare_summary)
        expect(AgentHarness.conductor).not_to receive(:execute_direct)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error do |error|
            expect(error).to be_a(Temporalio::Error::ApplicationError)
            expect(error.type).to eq("ConflictRepairScopeRejected")
          end

        expect(agent_run.reload.external_metadata.dig("conflict_repair_scope_assessment", "status")).to eq("unavailable")
        expect(Timeout).to have_received(:timeout)
          .with(1.0, described_class::ComparisonDeadlineExceeded)
      end

      it "records an unavailable assessment without a request when no assessment budget remains" do
        allow(activity).to receive_messages(
          remaining_activity_seconds: described_class::PUBLICATION_RESERVE_SECONDS.to_f,
          publication_budget_seconds: 0.0
        )
        expect(AgentHarness.conductor).not_to receive(:execute_direct)
        expect(github_client).not_to receive(:compare_summary)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error do |error|
            expect(error).to be_a(Temporalio::Error::ApplicationError)
            expect(error.type).to eq("ConflictRepairScopeRejected")
          end

        assessment = agent_run.reload.external_metadata.fetch("conflict_repair_scope_assessment")
        expect(assessment).to include(
          "status" => "unavailable",
          "head_sha" => agent_run.result_commit_sha,
          "integration_base_sha" => nil
        )
      end

      it "raises the typed review stop when the assessment request times out" do
        allow(AgentHarness.conductor).to receive(:execute_direct)
          .and_raise(AgentHarness::TimeoutError, "LLM request timeout exhausted")
        allow(activity).to receive(:publication_budget_seconds).and_return(0.0)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error do |error|
            expect(error).to be_a(Temporalio::Error::ApplicationError)
            expect(error.type).to eq("ConflictRepairScopeRejected")
          end

        expect(agent_run.reload.external_metadata.dig("conflict_repair_scope_assessment", "status")).to eq("unavailable")
      end

      it "persists the exact pushed commit before publication and keeps the stop when publication fails" do
        allow_scope_assessment(approved: false, base_paths: [ "docs/base.md" ], repair_paths: [ "Gemfile" ],
          explanation: "Gemfile is unrelated tooling")
        allow(github_client).to receive(:update_pull_request)
          .and_raise(GithubClient::ApiError.new("slow", status: 504))
        allow(github_client).to receive(:issue_comments).with(project.full_name, 42).and_raise(
          GithubClient::ApiError.new("slow", status: 504)
        )

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error do |error|
            expect(error).to be_a(Temporalio::Error::ApplicationError)
            expect(error.type).to eq("ConflictRepairScopeRejected")
            expect(error.message).to include("Gemfile is unrelated tooling")
          end

        assessment = agent_run.reload.external_metadata.fetch("conflict_repair_scope_assessment")
        expect(assessment).to include("status" => "rejected", "head_sha" => agent_run.result_commit_sha)
      end

      it "still raises the typed stop when rejection publication exceeds its reserve" do
        allow_scope_assessment(approved: false, base_paths: [ "docs/base.md" ], repair_paths: [ "Gemfile" ])
        allow(activity).to receive(:publication_budget_seconds).and_return(1.0)
        allow(Timeout).to receive(:timeout).and_call_original
        allow(Timeout).to receive(:timeout)
          .with(1.0, described_class::RejectionPublicationDeadlineExceeded)
          .and_raise(described_class::RejectionPublicationDeadlineExceeded)
        expect(github_client).not_to receive(:update_pull_request)
        allow(github_client).to receive(:issue_comments).with(project.full_name, 42).and_return([])

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error do |error|
            expect(error).to be_a(Temporalio::Error::ApplicationError)
            expect(error.type).to eq("ConflictRepairScopeRejected")
          end

        expect(github_client).not_to have_received(:add_comment)
        expect(Timeout).to have_received(:timeout)
          .with(1.0, described_class::RejectionPublicationDeadlineExceeded)

        phase = agent_run.agent_run_phases.find_by(phase_key: "complete_existing_pr_run")
        expect(phase.metadata["rejection_publication_skipped"]).to be(true)
        expect(phase.metadata["publication_elapsed_ms"]).to be_a(Numeric)
      end

      it "skips rejection publication when no publication budget remains" do
        allow_scope_assessment(approved: false, base_paths: [ "docs/base.md" ], repair_paths: [ "Gemfile" ])
        allow(activity).to receive(:publication_budget_seconds).and_return(0.0)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error do |error|
            expect(error).to be_a(Temporalio::Error::ApplicationError)
            expect(error.type).to eq("ConflictRepairScopeRejected")
          end

        expect(github_client).not_to have_received(:update_pull_request)
        expect(github_client).not_to have_received(:add_comment)
        expect(agent_run.reload).to be_running

        phase = agent_run.agent_run_phases.find_by(phase_key: "complete_existing_pr_run")
        expect(phase.metadata).to include("rejection_publication_skipped" => true)
      end

      context "when upstream comments are disabled" do
        let(:project) { create(:project, :upstream_pr_target) }

        it "skips rejection comments in upstream mode" do # @spec AUTO-MERGE-011
          allow_scope_assessment(approved: false, base_paths: [ "docs/base.md" ], repair_paths: [ "Gemfile" ])

          expect(github_client).not_to receive(:issue_comments)
          expect(github_client).not_to receive(:add_comment)

          expect { activity.execute(agent_run_id: agent_run.id) }
            .to raise_error(Temporalio::Error::ApplicationError, /requires human review/)
        end
      end

      it "skips rejection comment work in quiet mode" do # @spec QUIET-MODE-007
        project.update!(quiet_mode: true)
        project.effective_owner.settings.update!(agent_update_comment_mode: "summary")
        allow_scope_assessment(approved: false, base_paths: [ "docs/base.md" ], repair_paths: [ "Gemfile" ])

        expect(github_client).not_to receive(:issue_comments)
        expect(github_client).not_to receive(:add_comment)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /requires human review/)
        expect(AgentHarness.conductor).to have_received(:execute_direct).once
      end

      it "checks for an existing rejection before generating a retry summary" do # @spec AUTO-MERGE-011
        project.effective_owner.settings.update!(agent_update_comment_mode: "summary")
        allow_scope_assessment(approved: false, base_paths: [ "docs/base.md" ], repair_paths: [ "Gemfile" ])
        range_url = "#{project.github_url}/compare/pre-run-sha...#{agent_run.result_commit_sha}"
        allow(github_client).to receive(:issue_comments).with(project.full_name, 42)
          .and_return([ OpenStruct.new(body: "#{described_class::COMMENT_MARKER}\n#{range_url}") ])

        expect(github_client).not_to receive(:add_comment)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /requires human review/)
        expect(AgentHarness.conductor).to have_received(:execute_direct).once
      end

      it "reuses the persisted assessment on a retried attempt without re-assessing or duplicating the comment" do
        allow_scope_assessment(approved: false, base_paths: [ "docs/base.md" ], repair_paths: [ "Gemfile" ],
          explanation: "Gemfile is unrelated tooling")
        comments = []
        allow(github_client).to receive(:issue_comments).with(project.full_name, 42).and_return(comments)
        allow(github_client).to receive(:add_comment) do |_repo, _number, body|
          comments << OpenStruct.new(body: body)
        end

        2.times do
          expect { activity.execute(agent_run_id: agent_run.id) }
            .to raise_error(Temporalio::Error::ApplicationError, /requires human review/)
        end

        expect(AgentHarness.conductor).to have_received(:execute_direct).once
        expect(github_client).to have_received(:compare_summary).once
        expect(comments.count { |comment| comment.body.include?("Automatic conflict repair") }).to eq(1)
        assessment = agent_run.reload.external_metadata.fetch("conflict_repair_scope_assessment")
        expect(assessment).to include("status" => "rejected", "head_sha" => agent_run.result_commit_sha)
      end

      it "assesses freshly when the pushed head differs from the persisted assessment" do
        allow_scope_assessment(approved: false, base_paths: [ "docs/base.md" ], repair_paths: [ "Gemfile" ])
        allow(github_client).to receive(:issue_comments).with(project.full_name, 42).and_return([])
        allow(activity).to receive(:publication_budget_seconds).and_return(0.0)
        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /requires human review/)

        agent_run.update!(result_commit_sha: "fff000fff456789012345678901234567890abcd")
        allow_conflict_repair_comparisons(base_files: [ "docs/base.md" ], result_files: [ "docs/base.md", "app/new.rb" ])
        allow_scope_assessment(approved: true, base_paths: [ "docs/base.md" ], repair_paths: [ "app/new.rb" ])

        activity.execute(agent_run_id: agent_run.id)

        expect(AgentHarness.conductor).to have_received(:execute_direct).twice
        expect(agent_run.reload.external_metadata.dig("conflict_repair_scope_assessment", "head_sha"))
          .to eq("fff000fff456789012345678901234567890abcd")
      end

      it "does not republish or re-assess once the run reached a terminal state" do
        allow_scope_assessment(approved: true, base_paths: [ "docs/base.md" ], repair_paths: [ "Gemfile" ])

        activity.execute(agent_run_id: agent_run.id)
        expect(agent_run.reload.status).to eq("completed")

        activity.execute(agent_run_id: agent_run.id)

        expect(AgentHarness.conductor).to have_received(:execute_direct).once
        expect(github_client).to have_received(:pull_request).once
      end

      it "records sanitized per-component elapsed diagnostics on the phase" do
        allow_scope_assessment(approved: false, base_paths: [ "docs/base.md" ], repair_paths: [ "Gemfile" ])
        allow(activity).to receive(:publication_budget_seconds).and_return(0.0)

        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(Temporalio::Error::ApplicationError, /requires human review/)

        phase = agent_run.agent_run_phases.find_by(phase_key: "complete_existing_pr_run")
        expect(phase.metadata).to include(
          "scope_assessment_status" => "rejected",
          "assessment_budget_seconds" => kind_of(Numeric),
          "assessment_elapsed_ms" => kind_of(Numeric),
          "publication_elapsed_ms" => kind_of(Numeric)
        )
        expect(phase.metadata.keys).not_to include("prompt")
      end

      it "bounds the update-summary request by the remaining deadline" do
        enable_summary_comments
        allow_conflict_repair_comparisons(
          base_files: [ "docs/base.md" ],
          result_files: [ "docs/base.md", "app/models/provider.rb" ]
        )
        allow(activity).to receive(:remaining_activity_seconds)
          .and_return(described_class::PUBLICATION_RESERVE_SECONDS + 9.0)
        allow(Llm::Request).to receive(:call)
          .and_return(approved_request_response(repair_paths: [ "app/models/provider.rb" ]))

        activity.execute(agent_run_id: agent_run.id)

        expect(Llm::Request).to have_received(:call)
          .with(prompt: kind_of(String), agent_run: kind_of(AgentRun),
            timeout: 9.0).twice
      end
    end

    it "deducts the summary comparison read before admitting the summary request" do # @spec TEMPORAL-ORCHESTRATION-018
      enable_summary_comments
      remaining = 30.0
      allow(activity).to receive(:remaining_activity_seconds) { remaining }
      allow(github_client).to receive(:compare_summary) do |_repository, _base_sha, _head_sha|
        remaining -= 4.0
        summary_comparison
      end
      allow(Llm::Request).to receive(:call).and_return(summary_response)

      activity.execute(agent_run_id: agent_run.id)

      expect(Llm::Request).to have_received(:call)
        .with(prompt: kind_of(String), agent_run: kind_of(AgentRun),
          timeout: be <= 11.0)
    end

    # @spec QUIET-MODE-007
    it "skips the summary comment when the project has quiet mode enabled" do
      project.update!(quiet_mode: true)
      enable_summary_comments

      expect(github_client).not_to receive(:add_comment)
      # Quiet mode skips summary generation as well — no LLM tokens are spent
      # on building a comment body the suppression layer would drop anyway.
      expect(AgentHarness.conductor).not_to receive(:execute_direct)

      activity.execute(agent_run_id: agent_run.id)

      expect(agent_run.reload.status).to eq("completed")
    end

    # @spec QUIET-MODE-007
    it "skips the duplicate-aware post before the API call when quiet mode is on" do
      project.update!(quiet_mode: true)

      expect(github_client).not_to receive(:issue_comments)
      expect(github_client).not_to receive(:add_comment)

      activity.execute(agent_run_id: agent_run.id)
    end

    it "still posts the summary comment when quiet mode is off (default)" do
      project.update!(quiet_mode: false)
      enable_summary_comments

      expect(github_client).to receive(:add_comment).once

      activity.execute(agent_run_id: agent_run.id)
    end

    it "summarizes only the new push when a pre-run PR head SHA was recorded" do
      agent_run.update!(external_metadata: { "pre_run_head_sha" => "fedcba9876543210012345678901234567890abc" })
      enable_summary_comments

      expect(github_client).to receive(:compare_summary)
        .with(project.full_name, "fedcba9876543210012345678901234567890abc", agent_run.result_commit_sha)
        .and_return(summary_comparison)

      activity.execute(agent_run_id: agent_run.id)
    end

    it "skips the comment when summary comments are enabled but no commit range exists" do
      project.effective_owner.settings.update!(agent_update_comment_mode: "summary")

      expect(github_client).not_to receive(:compare_summary)
      expect(github_client).not_to receive(:add_comment)

      activity.execute(agent_run_id: agent_run.id)
    end

    it "skips the comment when summary generation fails" do
      enable_summary_comments
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(
        instance_double(
          AgentHarness::Response,
          success?: false,
          output: "",
          tokens: true,
          input_tokens: 90,
          output_tokens: 0,
          model: "claude-sonnet-4-6"
        )
      )

      expect(github_client).not_to receive(:add_comment)

      expect { activity.execute(agent_run_id: agent_run.id) }
        .to change(agent_run.token_usages, :count).by(1)
    end

    it "tracks tokens even when summary generation returns a blank body" do
      enable_summary_comments
      allow(AgentHarness.conductor).to receive(:execute_direct).and_return(
        instance_double(
          AgentHarness::Response,
          success?: true,
          output: %(\n```markdown\n```\n),
          tokens: true,
          input_tokens: 75,
          output_tokens: 4,
          model: "claude-sonnet-4-6"
        )
      )

      expect(github_client).not_to receive(:add_comment)

      expect { activity.execute(agent_run_id: agent_run.id) }
        .to change(agent_run.token_usages, :count).by(1)
    end

    it "identifies agent update comments" do
      expect(described_class.agent_update_comment?("#{described_class::COMMENT_MARKER}\nUpdate")).to be(true)
      expect(described_class.agent_update_comment?("## Agent Update\n\nLegacy summary")).to be(true)
      expect(described_class.agent_update_comment?("Agent pushed updates to this PR.")).to be(true)
      expect(described_class.agent_update_comment?("Please fix the parser error handling")).to be(false)
    end

    it "logs a system message" do
      activity.execute(agent_run_id: agent_run.id)

      log = agent_run.agent_run_logs.last
      expect(log.log_type).to eq("system")
      expect(log.content).to include("Pushed updates to existing PR")
    end

    it "updates issue paid_state to completed" do
      activity.execute(agent_run_id: agent_run.id)

      expect(issue.reload.paid_state).to eq("completed")
    end

    # @spec APPLE-ATTEMPT-013
    it "keeps the issue pending while completion waits for required verification" do
      enable_required_completion_verification
      enable_summary_comments
      issue.update!(pr_review_phase: "draft", draft_review_count: 2)
      agent_run.update!(tdd_phase: "test_writing")
      agent_run.update!(count_toward_draft_review_round: true, expected_draft_review_count: 2)
      allow(PullRequests::ReviewSurface).to receive(:call).and_return("Updated PR body")

      expect(github_client).not_to receive(:add_comment)

      expect { activity.execute(agent_run_id: agent_run.id) }
        .not_to have_enqueued_job(CaptureAgentRunSessionSummaryJob)

      expect(agent_run.reload.status).to eq("running")
      expect(issue.reload.paid_state).not_to eq("completed")
      expect(issue.reload.draft_review_count).to eq(2)
      expect(github_client).to have_received(:update_pull_request).with(project.full_name, 42, body: "Updated PR body")
    end

    # @spec APPLE-ATTEMPT-011
    it "does not repeat the agent update comment when a blocked gate activity retries" do
      enable_summary_comments
      comments = []
      allow(AgentRun).to receive(:find).with(agent_run.id).and_return(agent_run)
      allow(agent_run).to receive(:complete!).and_raise(AppleVerificationAttempts::GateEnforcement::RequiredVerificationFailed)
      allow(github_client).to receive(:issue_comments).with(project.full_name, 42).and_return(comments)
      allow(github_client).to receive(:add_comment) do |_repo, _number, body|
        comments << OpenStruct.new(body: body)
      end

      2.times do
        expect { activity.execute(agent_run_id: agent_run.id) }
          .to raise_error(AppleVerificationAttempts::GateEnforcement::RequiredVerificationFailed)
      end

      expect(comments.count).to eq(1)
    end

    it "returns agent_run_id and PR details including review phase" do
      result = activity.execute(agent_run_id: agent_run.id)

      expect(result[:agent_run_id]).to eq(agent_run.id)
      expect(result[:pull_request_url]).to eq("https://github.com/#{project.full_name}/pull/42")
      expect(result[:pull_request_number]).to eq(42)
      expect(result[:pr_review_phase]).to eq("ready")
      expect(result[:tdd_returned_to_test_review]).to be(false)
    end

    it "returns whether the run sent the PR back to test review" do
      agent_run.update!(tdd_phase: "test_fixing", tdd_returned_to_test_review: true)

      result = activity.execute(agent_run_id: agent_run.id)

      expect(result[:tdd_returned_to_test_review]).to be(true)
    end

    it "refreshes the PR body for test-writing follow-up runs" do # @spec TDD-PR-001
      agent_run.update!(tdd_phase: "test_writing")
      allow(PullRequests::ReviewSurface).to receive(:call)
        .and_return("## Summary\n\nExisting draft body\n\n## Test Outline\n\n```text\nWidget\n```")

      activity.execute(agent_run_id: agent_run.id)

      expect(github_client).to have_received(:update_pull_request).with(
        project.full_name,
        42,
        body: include("## Test Outline")
      )
    end

    it "returns a revised test-writing commit to fresh review" do # @spec TDD-PR-007
      agent_run.update!(tdd_phase: "test_writing")
      issue.update!(github_number: 42, labels: [ "paid-test-changes-requested" ])

      activity.execute(agent_run_id: agent_run.id)

      expect(github_client).to have_received(:add_labels_to_issue)
        .with(project.full_name, 42, [ "paid-tests-ready-for-review" ])
      expect(github_client).to have_received(:remove_label_from_issue)
        .with(project.full_name, 42, "paid-test-changes-requested")
      expect(issue.reload.labels).to contain_exactly("paid-tests-ready-for-review")
    end

    it "enqueues ProcessRunQueueJob" do
      expect { activity.execute(agent_run_id: agent_run.id) }
        .to have_enqueued_job(ProcessRunQueueJob)
    end

    # @spec SESSION-SUMMARY-001
    it "enqueues session-summary capture" do
      expect { activity.execute(agent_run_id: agent_run.id) }
        .to have_enqueued_job(CaptureAgentRunSessionSummaryJob).with(agent_run.id)
    end

    it "reports cancellation when the run is already cancelled" do
      agent_run.cancel!

      expect(github_client).not_to receive(:pull_request)
      expect(github_client).not_to receive(:add_comment)

      result = activity.execute(agent_run_id: agent_run.id)

      expect(agent_run.reload.status).to eq("cancelled")
      expect(issue.reload.paid_state).not_to eq("completed")
      expect(result).to include(skipped: true, cancelled: true)
    end

    it "increments draft_review_count for successful tracked draft followups" do
      issue.update!(pr_review_phase: "draft", draft_review_count: 2)
      agent_run.update!(
        count_toward_draft_review_round: true,
        expected_draft_review_count: 2
      )

      activity.execute(agent_run_id: agent_run.id)

      expect(issue.reload.draft_review_count).to eq(3)
    end

    it "does not double-count tracked draft followups on retry" do
      issue.update!(pr_review_phase: "draft", draft_review_count: 2)
      agent_run.update!(
        count_toward_draft_review_round: true,
        expected_draft_review_count: 2
      )

      2.times { activity.execute(agent_run_id: agent_run.id) }

      expect(issue.reload.draft_review_count).to eq(3)
    end

    it "records the draft round only after the run completes successfully" do
      issue.update!(pr_review_phase: "draft", draft_review_count: 2)
      agent_run.update!(
        count_toward_draft_review_round: true,
        expected_draft_review_count: 2
      )
      allow(AgentRun).to receive(:find).with(agent_run.id).and_return(agent_run)

      expect(agent_run).to receive(:complete!).ordered.and_wrap_original do |method, **kwargs|
        # Draft round must NOT yet be recorded at this point
        expect(issue.reload.draft_review_count).to eq(2)
        method.call(**kwargs)
      end

      activity.execute(agent_run_id: agent_run.id)
      expect(issue.reload.draft_review_count).to eq(3)
    end

    it "handles comment failure gracefully" do
      enable_summary_comments
      allow(github_client).to receive(:add_comment)
        .and_raise(GithubClient::ApiError.new("forbidden", status: 403))

      expect { activity.execute(agent_run_id: agent_run.id) }.not_to raise_error
      expect(agent_run.reload.status).to eq("completed")
    end

    context "without an issue" do
      let(:agent_run) do
        create(:agent_run, :running, project: project, issue: nil,
          source_pull_request_number: 42,
          custom_prompt: "Fix review comments",
          result_commit_sha: "abc123def456789012345678901234567890abcd")
      end

      it "completes without updating issue state" do
        activity.execute(agent_run_id: agent_run.id)

        expect(agent_run.reload.status).to eq("completed")
      end
    end

    it "does not increment draft_review_count for untracked runs" do
      issue.update!(pr_review_phase: "draft", draft_review_count: 2)

      activity.execute(agent_run_id: agent_run.id)

      expect(issue.reload.draft_review_count).to eq(2)
    end

    it "does not increment draft_review_count when completion fails" do
      issue.update!(pr_review_phase: "draft", draft_review_count: 2)
      agent_run.update!(
        count_toward_draft_review_round: true,
        expected_draft_review_count: 2
      )
      allow(AgentRun).to receive(:find).with(agent_run.id).and_return(agent_run)
      allow(agent_run).to receive(:complete!).and_raise(ActiveRecord::ConnectionTimeoutError)

      expect {
        activity.execute(agent_run_id: agent_run.id)
      }.to raise_error(ActiveRecord::ConnectionTimeoutError)

      expect(issue.reload.draft_review_count).to eq(2)
    end
  end

  def enable_summary_comments
    project.effective_owner.settings.update!(agent_update_comment_mode: "summary")
    if summary_base_sha.blank?
      agent_run.update!(external_metadata: { "pre_run_head_sha" => "fedcba9876543210012345678901234567890abc" })
    end

    base_sha = agent_run.reload.external_metadata["pre_run_head_sha"]
    allow(github_client).to receive(:compare_summary)
      .with(project.full_name, base_sha, agent_run.result_commit_sha)
      .and_return(summary_comparison)
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(summary_response)
  end

  def allow_conflict_repair_comparisons(base_files:, result_files:)
    pre_run_sha = agent_run.external_metadata.fetch("pre_run_head_sha")
    allow(github_client).to receive(:compare_summary)
      .with(project.full_name, pr_data.base.sha, agent_run.result_commit_sha)
      .and_return(files_payload(result_files))
    pre_run_tree = result_files.to_h { |path| [ path, "pre-#{path}" ] }
    integration_base_tree = base_files.to_h { |path| [ path, "base-#{path}" ] }
    result_tree = result_files.to_h { |path| [ path, integration_base_tree.fetch(path, "repair-#{path}") ] }
    allow(github_client).to receive(:tree_blobs).with(project.full_name, pre_run_sha).and_return(pre_run_tree)
    allow(github_client).to receive(:tree_blobs).with(project.full_name, pr_data.base.sha).and_return(integration_base_tree)
    allow(github_client).to receive(:tree_blobs).with(project.full_name, agent_run.result_commit_sha).and_return(result_tree)
  end

  def files_payload(paths)
    { files: paths.map { |path| { filename: path, patch: "@@ #{path}" } } }
  end

  def allow_scope_assessment(approved:, base_paths:, repair_paths:, explanation: "Repair is in scope")
    allow(AgentHarness.conductor).to receive(:execute_direct).and_return(
      instance_double(
        AgentHarness::Response,
        success?: true,
        output: {
          approved: approved,
          explanation: explanation,
          base_imported_paths: base_paths,
          repair_authored_paths: repair_paths
        }.to_json
      )
    )
  end

  def approved_request_response(base_paths: [ "docs/base.md" ], repair_paths: [ "Gemfile" ])
    instance_double(
      AgentHarness::Response,
      success?: true,
      output: {
        approved: true,
        explanation: "Repair is in scope",
        base_imported_paths: base_paths,
        repair_authored_paths: repair_paths
      }.to_json,
      tokens: true,
      input_tokens: 100,
      output_tokens: 20,
      model: "claude-sonnet-4-6"
    )
  end

  def enable_required_completion_verification
    project.update!(apple_verification_mode: "on_demand")
    FeatureFlags.enable!(:apple_verification_workers, project:)
    create(
      :apple_verification_workflow_revision,
      :approved,
      project:,
      lifecycle_gate: "completion_verification",
      required_checks: [ "ios-app.tests" ],
      advisory_checks: []
    )
  end
end
