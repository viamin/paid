# frozen_string_literal: true

require "rails_helper"

RSpec.describe CloseoutVerifications::Admit do
  let(:project) { create(:project) }
  let(:maintainer) { create(:user, :owner, account: project.account) }
  let(:source_issue) { create(:issue, project:) }
  let(:source_pr) { create(:issue, :pull_request, project:, github_number: 42, pr_review_phase: "merged") }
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
