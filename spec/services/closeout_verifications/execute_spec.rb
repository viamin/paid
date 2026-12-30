# frozen_string_literal: true

require "rails_helper"

RSpec.describe CloseoutVerifications::Execute do
  include NativeQueueSpecHelpers
  # @spec PARTIAL-CLOSEOUT-059
  let(:agent_run) do
    create(:agent_run, :queued, project:, issue:, agent_type: "internal_agent", goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL,
      synthetic: true, source_pull_request_number: source_pr.github_number, base_commit_sha: source_pr.merged_commit_sha,
      closeout_mapping_id: mapping.id, closeout_criterion_key: mapping.criterion_key,
      closeout_recipe_version: mapping.target_version, closeout_recipe_digest: mapping.target_digest)
  end
  let(:mapping) { approve_mapping }
  let(:recipe) { create(:pre_commit_requirement, project:, account: project.account, enabled: true, command: "bin/fixture-check") }
  let(:source_pr) do
    create(:issue, :pull_request, project:, parent_issue: issue, github_number: 42, github_state: "closed",
      pr_review_phase: "merged", merged_commit_sha: "a" * 40, last_scanned_head_sha: "b" * 40)
  end
  let(:issue) { create(:issue, project:) }
  let(:maintainer) { create(:user, :owner, account: project.account) }
  let(:project) { create(:project) }

  before do
    source_pr
    allow(TechnicalPrerequisites::CapabilityInspection).to receive(:call).and_return(
      TechnicalPrerequisites::CapabilityInspection::Result.new(host: "local", compatible_hosts: [ "local" ],
        failures: {}, requirements_error: nil, tool_sidecars_enabled: false, setup_action: nil))
    FeatureFlags.enable!(:automation_phases, project:)
    project.update!(automation_phase_settings: { "phases" => { "release_deployment" => true } })
    StagedCloseoutAdoption::Enroll.call(project:, actor: maintainer, enabled: true)
    create(:agent_run, :completed, project:, issue:, reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "criteria" => [ { "criterion" => "Merged evidence", "state" => "unmet" } ], "gaps" => []
    } })
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  context "with retained version-bound receipt integrity" do
    let(:mapping) do
      StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue:, attributes: {
        criterion_key: "Merged evidence", stage: "merged_revision", phase: "release_deployment",
        target_shape: "source_pr_merged_revision", execution_path: "technical_prerequisite",
        target_key: recipe.id, freshness_seconds: 60, environment_class: Rails.env.to_s,
        retry_policy: { "max_attempts" => 1, "evidence_validity" => "version_bound" }
      })
    end

    def verified_prepared_environment
      dependency_build = create(:review_dependency_build, project:, status: "succeeded",
        receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" })
      dependency_build.update!(dependency_key: ReviewDependencyImages::Manifest.new(dependency_build.manifest).key)
      image = create(:agent_image, account: project.account, architecture: dependency_build.manifest.fetch("architecture"),
        provenance: { "review_dependencies" => dependency_build.manifest })
      dependency_build.update!(agent_image: image)
      snapshot = ReviewDependencyImages::Selection.snapshot(project:, image_id: image.id).merge("selection_mode" => "closeout")
      capability = { "status" => "available", "bundle_exit_code" => 0, "native_load_exit_code" => 0,
                     "exit_code" => 0, "checked_at" => Time.current.utc.iso8601(6) }
      selection = { "status" => "selected", "run_id" => agent_run.id, "mapping_id" => mapping.id,
                    "mapping_revision" => mapping.revision, "recipe_digest" => mapping.target_digest,
                    "target_revision" => source_pr.merged_commit_sha, "dependency_key" => dependency_build.dependency_key }
      agent_run.update!(external_metadata: agent_run.external_metadata.merge(
        ReviewDependencyImages::Selection::KEY => snapshot, "review_dependency_capability" => capability))
      snapshot.slice("agent_image_id", "build_id", "image", "local_image_id", "host", "selection_mode")
        .merge("selection" => selection, "capability" => capability)
    end

    before do
      allow(TechnicalPrerequisites::ValidateExecution).to receive(:call) do
        validation_result("completed", { "checkout" => source_pr.merged_commit_sha,
          "prepared_environment" => verified_prepared_environment,
          "tool_identity" => [], "tool_endpoints" => [], "tool_sidecars" => [],
          "mcp_identity" => [], "mcp_sidecars" => [],
          "native" => { "exit_code" => 0, "stdout" => "original result" }, "cleanup" => { "completed" => true } })
      end
    end

    it "retains currentness for an unchanged terminal receipt after persistence" do
      execute_verification(agent_run:)

      expect(CloseoutVerifications::Evidence.records_for(issue).sole).to include("current" => true)
    end

    it "refuses a queued version-bound check after enrollment withdrawal before invoking the native verifier" do
      queued = agent_run
      reviewed = mapping.attributes
      StagedCloseoutAdoption::Enroll.call(project: Project.find(project.id), actor: maintainer, enabled: false)

      expect { described_class.call(agent_run: queued) }.not_to change(AgentRun, :count)

      expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
      expect(queued.reload).to have_attributes(status: "failed", closeout_verification_generation: 0)
      expect(queued.verification_result.fetch("closeout_verification"))
        .to include("outcome" => "stale", "error" => include("project_not_enrolled"))
      expect(mapping.reload.attributes).to eq(reviewed)
    end

    it "invalidates a terminal receipt when retained native output changes" do
      execute_verification(agent_run:)
      result = agent_run.reload.verification_result.deep_dup
      result.fetch("closeout_verification").fetch("technical_evidence").fetch("native")["stdout"] = "mutated result"
      agent_run.update!(verification_result: result)

      expect(CloseoutVerifications::Evidence.records_for(issue).sole).to include(
        "current" => false, "stale_reasons" => include("receipt_integrity_unavailable_or_changed"))
    end

    it "invalidates a version-bound receipt without its retained digest" do
      execute_verification(agent_run:)
      agent_run.update!(verification_result: agent_run.reload.verification_result.except("closeout_verification_digest"))

      expect(CloseoutVerifications::Evidence.records_for(issue).sole).to include(
        "current" => false, "stale_reasons" => include("receipt_integrity_unavailable_or_changed"))
    end

    it "refuses version-bound currentness when no native artifact was retained" do
      allow(TechnicalPrerequisites::ValidateExecution).to receive(:call).and_return(
        validation_result("completed", { "cleanup" => { "completed" => true } }))
      execute_verification(agent_run:)

      expect(CloseoutVerifications::Evidence.records_for(issue).sole).to include(
        "current" => false, "stale_reasons" => include("native_evidence_unavailable"))
    end
  end

  it "uses the limit bound into the reviewed staged target" do
    recipe.update!(native_timeout_seconds: 600)
    expect(TechnicalPrerequisites::ValidateExecution).to receive(:call)
      .with(agent_run:, native_command: recipe.command, native_timeout_seconds: 600)
      .and_return(validation_result("completed"))

    execute_verification(agent_run:)
  end

  # @spec PARTIAL-CLOSEOUT-067 STAGED-CLOSEOUT-ADOPTION-019
  context "with main-queue native dispatch" do
    before do
      allow(TechnicalPrerequisites::ValidateExecution).to receive(:call).and_return(validation_result("completed"))
    end

    it "leaves a legacy delivery queued and wakes the main scheduler" do
      expect { described_class.call(agent_run:) }.to have_enqueued_job(ProcessRunQueueJob)

      expect(agent_run.reload).to have_attributes(status: "queued", started_at: nil)
      expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
    end

    it "executes only on the host reserved by the scheduler" do
      allow(TechnicalPrerequisites::ValidateExecution).to receive(:call) do
        expect(AgentRun.capacity_inflight_for_host("remote").where(id: agent_run.id)).to exist
        expect(AgentRun.capacity_inflight_for_host("local").where(id: agent_run.id)).not_to exist
        validation_result("completed")
      end

      execute_verification(agent_run:, host: "remote")

      expect(agent_run.reload.external_metadata.dig("closeout_capacity", "host")).to eq("remote")
      expect(TechnicalPrerequisites::ValidateExecution).to have_received(:call).once
    end

    it "does not consume a current dispatch when an old delivery presents another identity" do
      dispatch_id = native_dispatch_id(agent_run)
      described_class.call(agent_run:, dispatch_id: "superseded")
      expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)

      described_class.call(agent_run:, dispatch_id:)
      described_class.call(agent_run:, dispatch_id:)
      expect(TechnicalPrerequisites::ValidateExecution).to have_received(:call).once
    end
  end

  context "with an admitted hosted CI observation" do
    let(:mapping) do
      StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue:, attributes: {
        criterion_key: "Merged evidence", stage: "merged_revision", phase: "release_deployment",
        target_shape: "source_pr_merged_revision", execution_path: "hosted_ci",
        target_key: ".github/workflows/ci.yml", freshness_seconds: 60
      })
    end
    let(:read_client) { instance_double(GithubClient) }
    let(:hosted_result) do
      CloseoutVerifications::CollectHostedCi::Result.new("passed", nil,
        { "kind" => "hosted_ci", "environment" => "github_actions", "provider_outcome" => "success",
          "coverage_outcome" => "complete", "summary" => { "example_count" => 12, "full_rspec_execution_complete" => true } })
    end

    before do
      allow(project).to receive(:client).and_return(read_client)
      allow(CloseoutVerifications::HostedCiContract).to receive(:resolve).and_return(
        key: ".github/workflows/ci.yml", version: "paid_rspec_full_v1:123:#{'c' * 40}", digest: "d" * 64)
      allow(CloseoutVerifications::CollectHostedCi).to receive(:call).and_return(hosted_result)
      allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
      allow(PartialCloseouts::AutoAudit).to receive(:call)
      allow(agent_run).to receive(:project).and_return(project)
      agent_run.update!(expected_remote_head_sha: "b" * 40, closeout_environment: "github_actions",
        external_metadata: agent_run.external_metadata.merge("closeout_verification" => { "hosted_ci" => {
          "run_id" => 51, "attempt" => 2, "expected_head_sha" => "b" * 40, "base_ref" => "main"
        } }))
    end

    # @spec HOSTED-CI-EVIDENCE-002 HOSTED-CI-EVIDENCE-011
    it "leaves a legacy delivery queued for the ordinary capacity scheduler" do
      expect { described_class.call(agent_run:) }.to have_enqueued_job(ProcessRunQueueJob)

      expect(agent_run.reload).to have_attributes(status: "queued", started_at: nil)
      expect(CloseoutVerifications::CollectHostedCi).not_to have_received(:call)
    end

    # @spec HOSTED-CI-EVIDENCE-002 HOSTED-CI-EVIDENCE-007
    it "collects only after a matching dispatch without fabricating a native command result" do
      execute_verification(agent_run:)

      expect(agent_run.reload.status).to eq("completed")
      evidence = agent_run.verification_result.fetch("closeout_verification")
      expect(evidence.fetch("hosted_ci")).to eq(hosted_result.evidence)
      expect(evidence).not_to have_key("technical_evidence")
      expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
      expect(CloseoutVerifications::CollectHostedCi).to have_received(:call).with(
        client: read_client, repository: project.full_name, target: { key: mapping.target_key,
          version: mapping.target_version, digest: mapping.target_digest }, run_id: 51, attempt: 2,
        expected_head_sha: "b" * 40, source_pr_number: 42, expected_base_ref: "main", deadline: kind_of(Numeric))
    end

    # @spec HOSTED-CI-EVIDENCE-002
    it "does not collect again on a duplicate terminal delivery" do
      dispatch_id = native_dispatch_id(agent_run)
      2.times { described_class.call(agent_run:, dispatch_id:) }

      expect(CloseoutVerifications::CollectHostedCi).to have_received(:call).once
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-007
    it "retains a collected result as stale when reviewed authority is revoked during collection" do
      allow(CloseoutVerifications::CollectHostedCi).to receive(:call) do
        mapping.update!(status: "revoked", invalidated_at: Time.current, invalidated_by: maintainer)
        hosted_result
      end

      execute_verification(agent_run:)

      expect(agent_run.reload.verification_result.dig("closeout_verification", "outcome")).to eq("stale")
      expect(agent_run.verification_result.dig("closeout_verification", "hosted_ci")).to eq(hosted_result.evidence)
      expect(PartialCloseouts::AutoAudit).not_to have_received(:call)
    end

    # @spec HOSTED-CI-EVIDENCE-002
    it "releases a mismatched remote dispatch without collecting against local unreserved resources" do
      execute_verification(agent_run:, host: "remote")

      expect(agent_run.reload).to have_attributes(status: "queued", started_at: nil)
      expect(agent_run.external_metadata).not_to have_key(TechnicalPrerequisites::ExecutionAdmission::DISPATCH_KEY)
      expect(CloseoutVerifications::CollectHostedCi).not_to have_received(:call)
      expect(AgentRun.capacity_inflight_for_host("remote").where(id: agent_run.id)).not_to exist
    end

    # @spec HOSTED-CI-EVIDENCE-002
    it "accepts a configured local-driver alias rather than requiring a literal host name" do
      local = Containers::Backends::LocalDocker.new(identifier: "control-plane")
      registry = Containers::HostRegistry::Registry.new(default_host: "control-plane", fallback_policy: "disabled", hosts: [
        Containers::HostRegistry::HostDefinition.new(identifier: "control-plane", backend: local, max_concurrent_runs: 2, fallback_enabled: false)
      ])
      allow(Containers).to receive(:host_registry).and_return(registry)

      execute_verification(agent_run:, host: "control-plane")

      expect(agent_run.reload.status).to eq("completed")
      expect(CloseoutVerifications::CollectHostedCi).to have_received(:call).once
    end
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-001 NATIVE-CLOSEOUT-VALIDATION-004
  it "records the actionable unavailable outcome when the prepared environment is rejected" do
    FeatureFlags.enable!(:prepared_closeout_dependencies, project:)
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
      .and_return(validation_result("unavailable", { "error" => "No compatible registered image for the merged target inputs" }))
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    execute_verification(agent_run:)

    expect(agent_run.reload.status).to eq("failed")
    expect(agent_run.reload.verification_result.dig("closeout_verification", "outcome")).to eq("unavailable")
    expect(agent_run.reload.error_message).to eq("No compatible registered image for the merged target inputs")
    expect(PartialCloseouts::AutoAudit).to have_received(:call).with(issue:).once
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-004 STAGED-CLOSEOUT-ADOPTION-019
  it "defers a project-paused run without pinning a prepared closeout selection" do
    FeatureFlags.enable!(:prepared_closeout_dependencies, project:)
    project.update!(scheduler_paused_at: Time.current)

    expect_paused_run_to_remain_unselected
  end

  it "defers an issue-paused run without pinning a prepared closeout selection" do
    FeatureFlags.enable!(:prepared_closeout_dependencies, project:)
    issue.update_column(:paused, true)

    expect_paused_run_to_remain_unselected
  end

  def expect_paused_run_to_remain_unselected
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)

    execute_verification(agent_run:)

    expect(agent_run.reload.status).to eq("queued")
    expect(agent_run.reload.external_metadata.dig("closeout_capacity", "reason")).to eq("project authority is paused")
    expect(agent_run.reload.external_metadata).not_to have_key(ReviewDependencyImages::Selection::KEY)
    expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
  end

  def execute_verification(agent_run:, host: "local")
    described_class.call(agent_run:, dispatch_id: native_dispatch_id(agent_run, host:))
  end

  def approve_mapping
    StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue:, attributes: {
      criterion_key: "Merged evidence", stage: "merged_revision", phase: "release_deployment",
      target_shape: "source_pr_merged_revision", execution_path: "technical_prerequisite",
      target_key: recipe.id, freshness_seconds: 60
    })
  end

  def validation_result(status, evidence = {})
    TechnicalPrerequisites::ValidateExecution::Result.new(status:, evidence:, setup_action: nil)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "requests exactly one report-only acceptance audit after a newly terminal passing result" do
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
      .and_return(validation_result("completed", { "native" => { "exit_code" => 0 }, "cleanup" => { "completed" => true } }))
    allow(PartialCloseouts::AutoAudit).to receive(:call).and_call_original

    execute_verification(agent_run:)

    expect(PartialCloseouts::AutoAudit).to have_received(:call).with(issue:).once
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "requests a report-only audit after a newly terminal failing result" do
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
      .and_return(validation_result("failed", { "native" => { "exit_code" => 1 }, "cleanup" => { "completed" => true } }))
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    execute_verification(agent_run:)

    expect(PartialCloseouts::AutoAudit).to have_received(:call).with(issue:).once
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "does not request an audit when the result is cancelled before execution" do
    agent_run.cancel!
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    execute_verification(agent_run:)

    expect(PartialCloseouts::AutoAudit).not_to have_received(:call)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "does not request an audit when claim refuses a stale mapping" do
    mapping.update_column(:target_digest, "changed")
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    execute_verification(agent_run:)

    expect(agent_run.reload.verification_result.dig("closeout_verification", "outcome")).to eq("stale")
    expect(PartialCloseouts::AutoAudit).not_to have_received(:call)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "does not request a second audit on a replayed delivery against an already-terminal run" do
    agent_run.update!(status: "completed", completed_at: Time.current)
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    execute_verification(agent_run:)

    expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
    expect(PartialCloseouts::AutoAudit).not_to have_received(:call)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "requests an audit after an unhandled pre-execution exception records a terminal outcome" do
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    described_class.record_exception!(agent_run:, error: ApplicationJob::PerformTimeoutError.new("timed out"))

    expect(agent_run.reload.verification_result.dig("closeout_verification", "outcome")).to eq("timeout")
    expect(PartialCloseouts::AutoAudit).to have_received(:call).with(issue:).once
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "never schedules implementation (create_pr) continuation work as a side effect" do
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
      .and_return(validation_result("completed", { "native" => { "exit_code" => 0 }, "cleanup" => { "completed" => true } }))

    expect { execute_verification(agent_run:) }.not_to change { AgentRun.where(goal: "create_pr").count }
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "does not request an audit when intent changes during verification" do
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call) do
      issue.update!(body: "Changed acceptance")
      validation_result("completed", { "native" => { "exit_code" => 0 } })
    end
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    execute_verification(agent_run:)

    expect(PartialCloseouts::AutoAudit).not_to have_received(:call)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "does not request an audit when the authoritative target changes during verification" do
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call) do
      source_pr.update!(merged_commit_sha: "b" * 40)
      validation_result("completed", { "native" => { "exit_code" => 0 } })
    end
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    execute_verification(agent_run:)

    expect(PartialCloseouts::AutoAudit).not_to have_received(:call)
  end

  %w[completed failed].each do |result_status|
    # @spec PARTIAL-CLOSEOUT-057
    it "admits one actual report-only audit after #{result_status} verification" do
      project.update!(auto_pick_enabled: true, created_by: maintainer)
      issue.update!(paid_state: "completed")
      source_pr.update!(parent_issue: issue, github_state: "closed")
      assessment_run = issue.agent_runs.sole
      assessment_run.update!(goal: "analyze_issue", pull_request_number: nil, pull_request_url: nil)
      assessment_run.update!(reconciliation: { "assessment" => {
        "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
        "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
        "criteria" => [ { "criterion" => "Merged evidence", "state" => "unmet" } ], "gaps" => []
      } })
      allow(TechnicalPrerequisites::ValidateExecution).to receive(:call).and_return(
        validation_result(result_status, { "native" => { "exit_code" => result_status == "completed" ? 0 : 1 } }))

      execute_verification(agent_run:)
      2.times { PartialCloseouts::AutoAudit.call(issue:) }

      audits = IssueContinuationRequest.where(issue:).where("evidence->>'continuation_mode' = ?", "acceptance_audit")
      expect(audits.count).to eq(1)
      expect(audits.sole.evidence.fetch("source_revision")).to eq(PartialCloseouts::Assessment.source_revision_for(issue))
      expect(AgentRun.find_by!(continuation_request_id: audits.sole.id).goal).to eq("analyze_issue")
      expect(issue.agent_runs.where(goal: "create_pr")).to be_empty
    end
  end
end
