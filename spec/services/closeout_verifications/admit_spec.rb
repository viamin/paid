# frozen_string_literal: true

require "rails_helper"

RSpec.describe CloseoutVerifications::Admit do
  let(:project) { create(:project) }
  let(:maintainer) { create(:user, :owner, account: project.account) }
  let(:source_issue) { create(:issue, project:) }
  let!(:source_pr) do
    create(:issue, :pull_request, project:, parent_issue: source_issue, github_number: 42, github_state: "closed",
      pr_review_phase: "merged", last_scanned_head_sha: "b" * 40, merged_commit_sha: merge_sha)
  end
  let!(:recipe) { create(:pre_commit_requirement, project:, account: project.account, enabled: true) }
  let!(:assessment_run) do
    create(:agent_run, :completed, project:, issue: source_issue, reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(source_issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(source_issue),
      "criteria" => [ { "criterion" => "Merged evidence", "state" => "unmet" } ], "gaps" => []
    } })
  end
  let(:merge_sha) { "a" * 40 }

  before do
    FeatureFlags.enable!(:automation_phases, project:)
    project.update!(automation_phase_settings: { "phases" => { "release_deployment" => true } })
    StagedCloseoutAdoption::Enroll.call(project:, actor: maintainer, enabled: true)
    create(:agent_run, :completed, project:, issue: source_issue, pull_request_number: source_pr.github_number,
      result_commit_sha: "b" * 40)
  end

  def approve_mapping(stage: "merged_revision", **overrides)
    StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue: source_issue, attributes: {
      criterion_key: "Merged evidence", stage:, phase: "release_deployment",
      target_shape: StagedCloseoutAdoption::Mappings::TARGET_SHAPES.fetch(stage),
      execution_path: "technical_prerequisite", target_key: recipe.id, freshness_seconds: 60
    }.merge(overrides))
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-009 STAGED-CLOSEOUT-ADOPTION-010
  it "admits exactly one non-triggerable synthetic run pinned to the observed merge" do
    mapping = approve_mapping

    outcome = described_class.call(source_pr:, merge_commit_sha: merge_sha)
    run = outcome.runs.fetch(0)

    expect(outcome).to be_admitted
    expect(run).to have_attributes(goal: "closeout_verification", status: "queued", synthetic: true,
      issue: source_issue, source_pull_request_number: 42, base_commit_sha: merge_sha,
      branch_name: a_string_matching(/\Acloseout-verification-[0-9a-f]{12}\z/),
      closeout_mapping_id: mapping.id, closeout_criterion_key: "Merged evidence",
      closeout_recipe_version: mapping.target_version, closeout_recipe_digest: mapping.target_digest)
    expect(AgentRun::TRIGGERABLE_GOALS).not_to include("closeout_verification")
    expect { described_class.call(source_pr:, merge_commit_sha: merge_sha) }
      .not_to change { AgentRun.where(goal: "closeout_verification").count }
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-009
  it "admits one run for every eligible mapping for the same issue and pull request" do
    assessment = assessment_run.reconciliation.fetch("assessment")
    assessment["criteria"] << { "criterion" => "Second merged check", "state" => "unmet" }
    assessment_run.update!(reconciliation: { "assessment" => assessment })
    mappings = [ approve_mapping, approve_mapping(criterion_key: "Second merged check") ]

    outcome = described_class.call(source_pr:, merge_commit_sha: merge_sha)

    expect(outcome.runs.map(&:closeout_mapping_id)).to match_array(mappings.map(&:id))
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-015
  it "reconciles only the observed merged-revision mapping identity" do
    assessment = assessment_run.reconciliation.fetch("assessment")
    assessment["criteria"] << { "criterion" => "Second merged check", "state" => "unmet" }
    assessment_run.update!(reconciliation: { "assessment" => assessment })
    observed, sibling = [ approve_mapping, approve_mapping(criterion_key: "Second merged check") ]
    described_class.call(source_pr:, merge_commit_sha: merge_sha)
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear

    expect { described_class.call(source_pr:, merge_commit_sha: merge_sha, mapping_ids: [ observed.id ]) }
      .to have_enqueued_job(ProcessRunQueueJob).exactly(:once)
    expect(AgentRun.where(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL).pluck(:closeout_mapping_id))
      .to contain_exactly(observed.id, sibling.id)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-009 STAGED-CLOSEOUT-ADOPTION-010
  it "admits a follow-up merged pull request while an earlier verification remains queued" do
    mapping = approve_mapping
    described_class.call(source_pr:, merge_commit_sha: merge_sha)
    follow_up_pr = create(:issue, :pull_request, project:, github_number: 43, pr_review_phase: "merged")
    create(:agent_run, :completed, project:, issue: source_issue,
      pull_request_number: follow_up_pr.github_number, result_commit_sha: "c" * 40)

    outcome = described_class.call(source_pr: follow_up_pr, merge_commit_sha: "d" * 40)

    expect(outcome.runs).to contain_exactly(an_object_having_attributes(
      closeout_mapping_id: mapping.id, source_pull_request_number: 43, base_commit_sha: "d" * 40
    ))
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-010
  it "converges concurrent admission and does not renew a terminal result without a reviewed retry allowance" do
    approve_mapping(retry_policy: {})
    first = described_class.call(source_pr:, merge_commit_sha: merge_sha)
    replay = described_class.call(source_pr:, merge_commit_sha: merge_sha)
    run = AgentRun.find_by!(goal: "closeout_verification")
    run.update!(status: "completed", completed_at: Time.current)

    expect(first).to be_admitted
    expect(replay.reason).to eq("already_admitted")
    expect(described_class.call(source_pr:, merge_commit_sha: merge_sha).reason).to eq("retry_exhausted")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-010
  it "re-enqueues a queued admission left behind by an earlier deployment" do
    mapping = approve_mapping
    run = described_class.call(source_pr:, merge_commit_sha: merge_sha).runs.fetch(0)
    outcome = nil

    expect { outcome = described_class.call(source_pr:, merge_commit_sha: merge_sha) }
      .to have_enqueued_job(ProcessRunQueueJob)
    expect(outcome).to have_attributes(runs: [], reason: "already_admitted")
    expect(run.reload.status).to eq("queued")
    expect(run.closeout_mapping_id).to eq(mapping.id)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-015
  it "bounds merged-revision retry delivery to one job while reconciling every observed mapping" do
    previous_adapter = ProcessRunQueueJob.queue_adapter
    criteria = 7.times.map { |index| "Merged retry evidence #{index}" }
    assessment = assessment_run.reconciliation.fetch("assessment")
    assessment["criteria"] = criteria.map { |criterion| { "criterion" => criterion, "state" => "unmet" } }
    assessment_run.update!(reconciliation: { "assessment" => assessment })
    mappings = criteria.map { |criterion| approve_mapping(criterion_key: criterion, retry_policy: { "max_attempts" => 3 }) }
    merged_pr = create(:issue, :pull_request, project:, parent_issue: source_issue, github_number: 99,
      pr_review_phase: "merged", merged_commit_sha: merge_sha)
    described_class.call(source_pr: merged_pr, merge_commit_sha: merge_sha)
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    ProcessRunQueueJob.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)

    expect { CloseoutVerificationRetrySweepJob.perform_now }
      .to change { GoodJob::Job.unfinished.where(job_class: ProcessRunQueueJob.name).count }.by(1)
    expect { CloseoutVerificationRetrySweepJob.perform_now }
      .not_to change { GoodJob::Job.unfinished.where(job_class: ProcessRunQueueJob.name).count }
    expect(AgentRun.where(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, source_pull_request_number: merged_pr.github_number)
      .pluck(:closeout_mapping_id)).to match_array(mappings.map(&:id))
  ensure
    ProcessRunQueueJob.queue_adapter = previous_adapter
    GoodJob::Job.where(job_class: ProcessRunQueueJob.name).delete_all
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-010
  it "converges an insert race on the admission identity" do
    approve_mapping
    allow(AgentRun).to receive(:create!).and_raise(ActiveRecord::RecordNotUnique,
      "duplicate key value violates unique constraint \"#{described_class::IDENTITY_INDEX}\"")

    outcome = described_class.call(source_pr:, merge_commit_sha: merge_sha)

    expect(outcome).not_to be_admitted
    expect(outcome.reason).to eq("already_admitted")
    expect(AgentRun.where(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL)).to be_empty
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-010
  it "raises a uniqueness collision that does not match the admission identity" do
    approve_mapping
    allow(AgentRun).to receive(:create!).and_raise(ActiveRecord::RecordNotUnique)

    expect { described_class.call(source_pr:, merge_commit_sha: merge_sha) }
      .to raise_error(ActiveRecord::RecordNotUnique)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-010
  it "re-admits a verification whose job enqueue failed" do
    approve_mapping
    allow(ProcessRunQueueJob).to receive(:perform_later)
      .and_raise(ActiveRecord::StatementInvalid.new("transient enqueue failure"))

    expect { described_class.call(source_pr:, merge_commit_sha: merge_sha) }
      .to raise_error(ActiveRecord::StatementInvalid)
    expect(AgentRun.where(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL)).to be_empty

    allow(ProcessRunQueueJob).to receive(:perform_later).and_call_original

    expect { described_class.call(source_pr:, merge_commit_sha: merge_sha) }
      .to have_enqueued_job(ProcessRunQueueJob).exactly(:once)
    expect(AgentRun.where(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL)).to contain_exactly(
      an_object_having_attributes(status: "queued", base_commit_sha: merge_sha)
    )
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-010
  it "returns inspectable no-run reasons for paused authority, changed intent, and live targets" do
    approve_mapping
    project.pause!
    expect(described_class.call(source_pr:, merge_commit_sha: merge_sha).reason).to eq("project_paused")

    project.unpause!
    source_issue.update!(body: "Changed intent")
    expect(described_class.call(source_pr:, merge_commit_sha: merge_sha).reason).to eq("closeout assessment is stale")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-010
  it "does not treat a merge as a live-environment confirmation" do
    enrollment = project.staged_closeout_enrollment
    StagedCloseoutMapping.create!(account: project.account, project:, issue: source_issue,
      staged_closeout_enrollment: enrollment, reviewed_by: maintainer, criterion_key: "Merged evidence",
      criterion_digest: "criterion", stage: "live_environment", phase: "operations", target_shape: "live_signal",
      execution_path: "trusted_measurement", target_key: "digest_fixture", target_version: "1", target_digest: "digest",
      environment_class: "production", freshness_seconds: 60, revision: 1, reviewed_at: Time.current)

    expect(described_class.call(source_pr:, merge_commit_sha: merge_sha).reason).to eq("live_target_unconfirmed")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-010
  it "preserves a merged-revision eligibility failure when a live mapping also exists" do
    approve_mapping
    source_issue.update!(body: "Changed intent")
    enrollment = project.staged_closeout_enrollment
    StagedCloseoutMapping.create!(account: project.account, project:, issue: source_issue,
      staged_closeout_enrollment: enrollment, reviewed_by: maintainer, criterion_key: "Live evidence",
      criterion_digest: "criterion", stage: "live_environment", phase: "operations", target_shape: "live_signal",
      execution_path: "trusted_measurement", target_key: "digest_fixture", target_version: "1", target_digest: "digest",
      environment_class: "production", freshness_seconds: 60, revision: 1, reviewed_at: Time.current)

    expect(described_class.call(source_pr:, merge_commit_sha: merge_sha).reason).to eq("closeout assessment is stale")
  end

  context "with a reviewed hosted CI mapping" do
    let(:client) { instance_double(GithubClient) }

    before do
      allow(project).to receive(:client).and_return(client)
      allow(client).to receive_messages(
        hosted_ci_implementation_sha256: GithubClient::IMPLEMENTATION_SHA256,
        workflow_definition: { workflow_id: 123, path: ".github/workflows/ci.yml", definition_sha: "e" * 40, source_sha: "b" * 40 },
        pull_request_ci_context: { merged: true, merge_sha: merge_sha, head: "b" * 40, base_ref: "main" },
        full_verification_runs: [ { id: 51, run_attempt: 2, path: ".github/workflows/ci.yml", event: "pull_request",
          head_sha: "b" * 40, status: "completed", conclusion: "success" } ])
    end

    def approve_hosted_mapping(**overrides)
      approve_mapping(execution_path: "hosted_ci", target_key: ".github/workflows/ci.yml", **overrides)
    end

    def complete_hosted_verification(run, mapping)
      observed_at = Time.current
      source_pr.update!(merged_commit_sha: merge_sha)
      payload = {
        "kind" => "hosted_ci", "environment" => "github_actions", "provider_outcome" => "success",
        "coverage_outcome" => "complete",
        "workflow" => { "repository" => project.full_name, "path" => mapping.target_key, "workflow_id" => 123,
          "run_id" => 51, "attempt" => 2, "expected_head_sha" => "b" * 40, "profile" => "paid_rspec_full_v1" },
        "summary" => { "scope" => "full", "shard_count" => 5, "example_count" => 12,
          "passed_example_count" => 12, "pending_count" => 0, "failed_example_count" => 0,
          "errors_outside_of_examples_count" => 0, "report_coverage_complete" => true,
          "execution_authority_verified" => true, "coverage_indices" => [ 0, 1, 2, 3, 4 ],
          "full_rspec_execution_complete" => true, "context" => { "event_name" => "pull_request",
            "run_id" => "51", "attempt" => "2", "candidate_sha" => "c" * 40, "pr_head_sha" => "b" * 40,
            "base_sha" => "d" * 40, "policy_sha" => "d" * 40, "base_ref" => "main", "pr_number" => "42" } },
        "jobs" => CloseoutVerifications::CollectHostedCi::JOB_STEPS.keys.each_with_index.map do |name, index|
          { "id" => 100 + index, "name" => name, "status" => "completed", "conclusion" => "success" }
        end,
        "artifacts" => CloseoutVerifications::CollectHostedCi::ARTIFACT_NAMES.each_with_index.map do |name, index|
          { "id" => 200 + index, "name" => name, "digest" => "sha256:#{'d' * 64}", "size_in_bytes" => 100 }
        end
      }
      run.update!(status: "completed", completed_at: observed_at, verification_result: { "closeout_verification" => {
        "source_issue_id" => source_issue.id, "criterion" => mapping.criterion_key,
        "source_pr_number" => source_pr.github_number, "merged_commit_sha" => merge_sha,
        "recipe_version" => mapping.target_version, "recipe_digest" => mapping.target_digest,
        "mapping_id" => mapping.id, "generation" => 0, "outcome" => "passed",
        "hosted_ci" => payload, "hosted_observed_at" => observed_at.utc.iso8601(6),
        "environment" => { "mapping_environment_class" => "github_actions" }
      } })
    end

    [ [ "queued", "already_admitted" ], [ "running", "already_admitted" ],
      [ "failed", "retry_exhausted" ], [ "cancelled", "retry_cancelled" ] ].each do |status, reason|
      # @spec HOSTED-CI-EVIDENCE-002
      it "avoids hosted provider resolution for an existing #{status} identity" do
        approve_hosted_mapping
        run = described_class.call(source_pr:, merge_commit_sha: merge_sha).runs.fetch(0)
        run.update!(status:, completed_at: %w[failed cancelled].include?(status) ? 2.minutes.ago : nil)
        %i[default_branch_head workflow_definition pull_request_ci_context full_verification_runs].each do |method|
          expect(client).not_to receive(method)
        end
        ActiveJob::Base.queue_adapter.enqueued_jobs.clear

        outcome = described_class.call(source_pr:, merge_commit_sha: merge_sha)

        expect(outcome).to have_attributes(runs: [], reason:)
        expect(AgentRun.where(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL).count).to eq(1)
        expect(run.reload.status).to eq(status)
        expect(ActiveJob::Base.queue_adapter.enqueued_jobs.count { |job| job[:job] == ProcessRunQueueJob })
          .to eq(status == "queued" ? 1 : 0)
      end
    end

    # @spec HOSTED-CI-EVIDENCE-002
    it "does not resolve a hosted target while its reviewed retry is in backoff" do
      approve_hosted_mapping(retry_policy: { "max_attempts" => 2 })
      run = described_class.call(source_pr:, merge_commit_sha: merge_sha).runs.fetch(0)
      run.update!(status: "failed", completed_at: Time.current)
      %i[default_branch_head workflow_definition pull_request_ci_context full_verification_runs].each do |method|
        expect(client).not_to receive(method)
      end

      expect(described_class.call(source_pr:, merge_commit_sha: merge_sha))
        .to have_attributes(runs: [], reason: "retry_backoff")
      expect(run.reload.closeout_verification_generation).to eq(0)
    end

    # @spec HOSTED-CI-EVIDENCE-002 HOSTED-CI-EVIDENCE-007
    it "keeps a current completed hosted result without re-resolving provider authority" do
      mapping = approve_hosted_mapping(retry_policy: { "max_attempts" => 2 })
      run = described_class.call(source_pr:, merge_commit_sha: merge_sha).runs.fetch(0)
      complete_hosted_verification(run, mapping)
      expect(CloseoutVerifications::Evidence.current_for_run?(run)).to be(true)
      %i[default_branch_head workflow_definition pull_request_ci_context full_verification_runs].each do |method|
        expect(client).not_to receive(method)
      end

      expect(described_class.call(source_pr:, merge_commit_sha: merge_sha))
        .to have_attributes(runs: [], reason: "already_current_result")
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-002
    it "freshly validates the target before an available reviewed retry generation" do
      approve_hosted_mapping(retry_policy: { "max_attempts" => 2 })
      prior = described_class.call(source_pr:, merge_commit_sha: merge_sha).runs.fetch(0)
      prior.update!(status: "failed", completed_at: 2.minutes.ago)
      expect(client).not_to receive(:default_branch_head)
      expect(client).to receive(:workflow_definition).and_return(
        workflow_id: 123, path: ".github/workflows/ci.yml", definition_sha: "e" * 40, source_sha: "b" * 40)

      admitted = described_class.call(source_pr:, merge_commit_sha: merge_sha).runs.fetch(0)

      expect(admitted.closeout_verification_generation).to eq(1)
      expect(prior.reload).to have_attributes(status: "failed", closeout_verification_generation: 0)
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-002
    it "refuses changed provider authority instead of spending an available retry generation" do
      approve_hosted_mapping(retry_policy: { "max_attempts" => 2 })
      prior = described_class.call(source_pr:, merge_commit_sha: merge_sha).runs.fetch(0)
      prior.update!(status: "failed", completed_at: 2.minutes.ago)
      allow(client).to receive(:workflow_definition).and_return(
        workflow_id: 123, path: ".github/workflows/ci.yml", definition_sha: "f" * 40, source_sha: "b" * 40)
      expect(client).not_to receive(:pull_request_ci_context)
      expect(client).not_to receive(:full_verification_runs)

      expect(described_class.call(source_pr:, merge_commit_sha: merge_sha))
        .to have_attributes(runs: [], reason: "target_changed_or_unavailable")
      expect(AgentRun.where(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL).count).to eq(1)
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-002
    it "reconciles an eligible sibling without resolving an exhausted hosted mapping" do
      payload = assessment_run.reconciliation.fetch("assessment")
      payload["criteria"] << { "criterion" => "Second merged check", "state" => "unmet" }
      assessment_run.update!(reconciliation: { "assessment" => payload })
      exhausted = approve_hosted_mapping
      sibling = approve_hosted_mapping(criterion_key: "Second merged check")
      prior = described_class.call(source_pr:, merge_commit_sha: merge_sha, mapping_ids: [ exhausted.id ]).runs.fetch(0)
      prior.update!(status: "failed", completed_at: 2.minutes.ago)
      expect(client).not_to receive(:default_branch_head)
      expect(client).to receive(:workflow_definition).once.and_return(
        workflow_id: 123, path: ".github/workflows/ci.yml", definition_sha: "e" * 40, source_sha: "b" * 40)

      outcome = described_class.call(source_pr:, merge_commit_sha: merge_sha)

      expect(outcome.runs.map(&:closeout_mapping_id)).to eq([ sibling.id ])
      expect(prior.reload.closeout_verification_generation).to eq(0)
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-002 HOSTED-CI-EVIDENCE-003
    it "pins the provider attempt and tested head while retaining the separate merge anchor" do
      mapping = approve_hosted_mapping
      outcome = described_class.call(source_pr:, merge_commit_sha: merge_sha)
      run = outcome.runs.fetch(0)

      expect(run).to have_attributes(base_commit_sha: merge_sha, expected_remote_head_sha: "b" * 40,
        closeout_mapping_id: mapping.id, closeout_environment: "github_actions")
      expect(run.external_metadata.dig("closeout_verification", "hosted_ci")).to eq(
        "run_id" => 51, "attempt" => 2, "expected_head_sha" => "b" * 40, "base_ref" => "main")
    end

    # @spec HOSTED-CI-EVIDENCE-002 HOSTED-CI-EVIDENCE-006
    it "waits for hosted work without creating an execution attempt" do
      approve_hosted_mapping
      allow(client).to receive(:full_verification_runs).and_return([
        { id: 51, run_attempt: 2, path: ".github/workflows/ci.yml", event: "pull_request",
          head_sha: "b" * 40, status: "in_progress", conclusion: nil }
      ])

      expect { described_class.call(source_pr:, merge_commit_sha: merge_sha) }
        .not_to change { AgentRun.where(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL).count }
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-003
    it "refuses a provider merge that differs from the observed delivery anchor" do
      approve_hosted_mapping
      allow(client).to receive(:pull_request_ci_context).and_return(
        merged: true, merge_sha: "f" * 40, head: "b" * 40, base_ref: "main")

      expect { described_class.call(source_pr:, merge_commit_sha: merge_sha) }
        .not_to change { AgentRun.where(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL).count }
    end

    # @spec HOSTED-CI-EVIDENCE-002 HOSTED-CI-EVIDENCE-006
    it "selects the latest failed run instead of laundering it through an older success" do
      approve_hosted_mapping
      allow(client).to receive(:full_verification_runs).and_return([
        { id: 50, run_attempt: 1, path: ".github/workflows/ci.yml", event: "pull_request",
          head_sha: "b" * 40, status: "completed", conclusion: "success" },
        { id: 51, run_attempt: 2, path: ".github/workflows/ci.yml", event: "pull_request",
          head_sha: "b" * 40, status: "completed", conclusion: "failure" }
      ])

      run = described_class.call(source_pr:, merge_commit_sha: merge_sha).runs.fetch(0)
      expect(run.external_metadata.dig("closeout_verification", "hosted_ci", "run_id")).to eq(51)
    end

    # @spec HOSTED-CI-EVIDENCE-002
    it "leaves a queued provider identity immutable on duplicate delivery" do
      approve_hosted_mapping
      run = described_class.call(source_pr:, merge_commit_sha: merge_sha).runs.fetch(0)
      original = run.external_metadata.deep_dup
      allow(client).to receive(:full_verification_runs).and_raise("queued work must not be rediscovered")

      expect { described_class.call(source_pr:, merge_commit_sha: merge_sha) }
        .not_to change { AgentRun.where(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL).count }
      expect(run.reload.external_metadata).to eq(original)
    end

    # @spec HOSTED-CI-EVIDENCE-002
    it "reserves the configured control-plane host with normal resources and no remote fallback" do
      local = Containers::Backends::LocalDocker.new(identifier: "control-plane")
      remote = instance_double(Containers::Backends::RemoteDocker, identifier: "remote")
      registry = Containers::HostRegistry::Registry.new(default_host: "remote", fallback_policy: "capacity_aware", hosts: [
        Containers::HostRegistry::HostDefinition.new(identifier: "remote", backend: remote, max_concurrent_runs: 2, fallback_enabled: true),
        Containers::HostRegistry::HostDefinition.new(identifier: "control-plane", backend: local, max_concurrent_runs: 2, fallback_enabled: true)
      ])
      allow(Containers).to receive(:host_registry).and_return(registry)
      approve_hosted_mapping

      run = described_class.call(source_pr:, merge_commit_sha: merge_sha).runs.fetch(0)

      expect(run.external_metadata.fetch("container_host_selection")).to eq(
        "explicit_host" => "control-plane", "fallback" => "disabled", "source" => "hosted_ci_collector")
      expect(Capacity::RequestedResources.for_agent_run(run)).to eq(
        Capacity::RequestedResources.for_context(user: project.effective_owner, project:))
    end

    # @spec HOSTED-CI-EVIDENCE-002
    it "does not spend a generation when no control-plane capacity host is configured" do
      remote = instance_double(Containers::Backends::RemoteDocker, identifier: "remote")
      registry = Containers::HostRegistry::Registry.new(default_host: "remote", fallback_policy: "disabled", hosts: [
        Containers::HostRegistry::HostDefinition.new(identifier: "remote", backend: remote, max_concurrent_runs: 2, fallback_enabled: true)
      ])
      allow(Containers).to receive(:host_registry).and_return(registry)
      approve_hosted_mapping
      expect(client).not_to receive(:full_verification_runs)

      outcome = described_class.call(source_pr:, merge_commit_sha: merge_sha)

      expect(outcome).not_to be_admitted
      expect(outcome.reason).to eq("hosted_collector_host_unavailable")
    end

    [ [ "paused source", "source_issue_paused" ], [ "closed source", "source_issue_closed" ],
      [ "disabled phase", "phase_policy_disabled" ] ].each do |scope, reason|
      # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-002
      it "does not wake a queued hosted identity after a #{scope} withdraws local authority" do
        approve_hosted_mapping
        run = described_class.call(source_pr:, merge_commit_sha: merge_sha).runs.fetch(0)
        case scope
        when "paused source"
          allow(client).to receive(:add_labels_to_issue).and_return([])
          source_issue.update!(paused: true)
        when "closed source" then source_issue.update!(github_state: "closed")
        when "disabled phase"
          project.update!(automation_phase_settings: { "phases" => { "release_deployment" => false } })
        end
        expected_status = scope == "closed source" ? "cancelled" : "queued"
        expect(run.reload.status).to eq(expected_status)
        ActiveJob::Base.queue_adapter.enqueued_jobs.clear
        %i[default_branch_head workflow_definition pull_request_ci_context full_verification_runs].each do |method|
          expect(client).not_to receive(method)
        end

        outcome = described_class.call(source_pr:, merge_commit_sha: merge_sha)

        expect(outcome).to have_attributes(runs: [], reason:)
        expect(ActiveJob::Base.queue_adapter.enqueued_jobs).to be_empty
        expect(run.reload).to have_attributes(status: expected_status, closeout_verification_generation: 0)
      end
    end
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  context "with separately reviewed native renewal allowance" do
    let(:mapping) do
      approve_mapping(environment_class: Rails.env.to_s,
        retry_policy: { "max_attempts" => 1, "max_renewals" => 1, "renewal_backoff_seconds" => 60 })
    end

    def completed_native_receipt(outcome: "passed", exit_code: 0, technical_evidence: nil)
      source_pr.update!(merged_commit_sha: merge_sha)
      mapping
      run = described_class.call(source_pr:, merge_commit_sha: merge_sha).runs.sole
      receipt = {
        "source_issue_id" => source_issue.id, "criterion" => mapping.criterion_key,
        "source_pr_number" => source_pr.github_number, "merged_commit_sha" => merge_sha,
        "recipe_version" => mapping.target_version, "recipe_digest" => mapping.target_digest,
        "mapping_id" => mapping.id, "generation" => 0, "outcome" => outcome,
        "recorded_at" => 2.minutes.ago.iso8601,
        "environment" => { "mapping_environment_class" => mapping.environment_class },
        "technical_evidence" => technical_evidence || {
          "native" => { "exit_code" => exit_code, "stdout" => "verified", "stderr" => "" },
          "cleanup" => { "completed" => true }
        }
      }
      run.update!(status: outcome == "passed" ? "completed" : "failed", completed_at: 2.minutes.ago,
        verification_result: { "closeout_verification" => receipt,
          "closeout_verification_digest" => CloseoutVerifications::Evidence.receipt_digest_for(receipt) })
      run
    end

    it "renews an unchanged expired receipt through normal native admission" do
      first = completed_native_receipt

      renewed = described_class.call(source_pr:, merge_commit_sha: merge_sha)

      expect(renewed.runs).to contain_exactly(have_attributes(closeout_verification_generation: 1))
      expect(first.reload.status).to eq("completed")
    end

    it "withdraws and restores renewal enrollment without changing the reviewed allowance or old receipt" do
      first = completed_native_receipt
      history = first.attributes
      reviewed = mapping.attributes
      StagedCloseoutAdoption::Enroll.call(project: Project.find(project.id), actor: maintainer, enabled: false)

      expect {
        stopped = described_class.call(source_pr:, merge_commit_sha: merge_sha)
        expect(stopped.runs).to be_empty
        expect(stopped.reason).to eq("project_not_enrolled")
      }.not_to change(AgentRun, :count)
      expect(first.reload.attributes).to eq(history)
      expect(mapping.reload.attributes).to eq(reviewed)

      StagedCloseoutAdoption::Enroll.call(project: Project.find(project.id), actor: maintainer, enabled: true)
      expect(described_class.call(source_pr:, merge_commit_sha: merge_sha).runs)
        .to contain_exactly(have_attributes(closeout_verification_generation: 1))
      expect(first.reload.attributes).to eq(history)
    end

    it "refuses to renew a mutated native artifact" do
      first = completed_native_receipt
      result = first.verification_result.deep_dup
      result.fetch("closeout_verification").fetch("technical_evidence").fetch("native")["stdout"] = "changed"
      first.update!(verification_result: result)

      expect(described_class.call(source_pr:, merge_commit_sha: merge_sha).runs).to be_empty
    end

    it "refuses to renew a receipt with an unrecorded environment binding" do
      first = completed_native_receipt
      result = first.verification_result.deep_dup
      result.fetch("closeout_verification").delete("environment")
      first.update!(verification_result: result)

      expect(described_class.call(source_pr:, merge_commit_sha: merge_sha).runs).to be_empty
    end

    context "with remaining failed-check allowance" do
      let(:mapping) do
        approve_mapping(environment_class: Rails.env.to_s,
          retry_policy: { "max_attempts" => 2, "max_renewals" => 0 })
      end

      it "does not spend another native attempt on an unclassified command failure" do
        first = completed_native_receipt(outcome: "failed", exit_code: 1)
        receipt = first.verification_result.deep_dup

        outcome = described_class.call(source_pr:, merge_commit_sha: merge_sha)

        expect(outcome.runs).to be_empty
        expect(outcome.reason).to eq("failure_diagnosis_required")
        expect(first.reload.verification_result).to eq(receipt)
      end

      context "with a reviewed unavailable-environment retry" do
        let(:mapping) do
          approve_mapping(environment_class: Rails.env.to_s, retry_policy: {
            "max_attempts" => 2, "max_renewals" => 0, "retryable_outcomes" => [ "unavailable" ]
          })
        end
        let(:failed_setup) do
          completed_native_receipt(outcome: "unavailable", technical_evidence: {
            "status" => "unavailable", "setup_action" => "Restore the compatible execution backend.",
            "cleanup" => { "attempted" => false, "reason" => "environment_not_provisioned" }
          })
        end

        def capability_result(ready:)
          TechnicalPrerequisites::CapabilityInspection::Result.new(
            host: ready ? "local" : nil, compatible_hosts: ready ? [ "local" ] : [],
            failures: {}, requirements_error: nil, tool_sidecars_enabled: false,
            setup_action: ready ? nil : "Restore the compatible execution backend.")
        end

        it "waits for the existing capability check to release setup repair" do
          failed_setup
          allow(TechnicalPrerequisites::CapabilityInspection).to receive(:call).and_return(capability_result(ready: false))

          result = described_class.call(source_pr:, merge_commit_sha: merge_sha)

          expect(result.runs).to be_empty
          expect(result.reason).to eq("failure_repair_required")
        end

        it "resumes within the same reviewed allowance after a verified setup release" do
          first = failed_setup
          receipt = first.verification_result.deep_dup
          completed_at = first.completed_at
          allow(TechnicalPrerequisites::CapabilityInspection).to receive(:call).and_return(capability_result(ready: true))

          result = described_class.call(source_pr:, merge_commit_sha: merge_sha)

          expect(result.runs.size).to eq(1)
          renewed = result.runs.sole
          expect(renewed.closeout_verification_generation).to eq(1)
          expect(renewed.external_metadata.fetch("closeout_recovery")).to include(
            "from_run_id" => first.id, "capability" => "runnable", "host" => "local")
          expect(first.reload.verification_result).to eq(receipt)
          expect(first.completed_at).to eq(completed_at)
        end

        it "does not treat an owned container as a pre-provision absence" do
          failed_setup.update!(container_id: "still-owned-fixture-container")
          allow(TechnicalPrerequisites::CapabilityInspection).to receive(:call).and_return(capability_result(ready: true))

          result = described_class.call(source_pr:, merge_commit_sha: merge_sha)

          expect(result.runs).to be_empty
          expect(result.reason).to eq("cleanup_required")
        end
      end
    end
  end
end
