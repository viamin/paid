# frozen_string_literal: true

require "rails_helper"

RSpec.describe CloseoutVerifications::Evidence do
  # @spec TEST-SUITE-011, TEST-SUITE-017
  include_context "with stable project"
  let(:maintainer) { create(:user, :owner, account: project.account) }
  let(:source_issue) { create(:issue, project:, body: "## Acceptance\n- Merged evidence") }
  let(:source_pr) do
    create(:issue, :pull_request, project:, parent_issue: source_issue, github_number: 42, github_state: "closed",
      pr_review_phase: "merged", merged_commit_sha: "a" * 40, last_scanned_head_sha: "b" * 40)
  end
  let!(:recipe) { create(:pre_commit_requirement, project:, account: project.account, enabled: true) }
  let(:criteria) { [ "Merged evidence" ] }

  before do
    FeatureFlags.enable!(:automation_phases, project:)
    project.update!(automation_phase_settings: { "phases" => { "release_deployment" => true } })
    StagedCloseoutAdoption::Enroll.call(project:, actor: maintainer, enabled: true)
  end

  def persist_assessment!(issue: source_issue, criterion_keys: criteria)
    create(:agent_run, :completed, project: issue.project, issue:, reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "criteria" => criterion_keys.map { |key| { "criterion" => key, "state" => "unmet" } }, "gaps" => []
    } })
  end

  def approve_mapping(issue: source_issue, criterion_key: "Merged evidence", retry_policy: {})
    StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue:, attributes: {
      criterion_key:, stage: "merged_revision", phase: "release_deployment",
      target_shape: "source_pr_merged_revision", execution_path: "technical_prerequisite",
      target_key: recipe.id, freshness_seconds: 60, retry_policy:
    })
  end

  def approve_live_mapping
    StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue: source_issue, attributes: {
      criterion_key: "Live evidence", stage: "live_environment", phase: "operations",
      target_shape: "live_signal", execution_path: "trusted_measurement",
      target_key: "agent_planning_hold_reconciliation_closed_count", environment_class: Rails.env.to_s,
      freshness_seconds: 60
    })
  end

  def create_live_verification_run(mapping:, target_revision:)
    attempt = create(:trusted_measurement_attempt, :succeeded, project:, issue: source_issue,
      external_issue_number: source_issue.github_number, criterion_key: mapping.criterion_key,
      check_key: mapping.target_key, check_version: mapping.target_version, deployed_revision: target_revision)
    create(:agent_run, project:, issue: source_issue, agent_type: "internal_agent",
      goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, synthetic: true, status: "completed", completed_at: Time.current,
      closeout_mapping_id: mapping.id, closeout_criterion_key: mapping.criterion_key,
      closeout_recipe_version: mapping.target_version, closeout_recipe_digest: mapping.target_digest,
      closeout_environment: mapping.environment_class, closeout_target_revision: target_revision,
      closeout_measurement_attempt: attempt,
      verification_result: { "closeout_verification" => {
        "source_issue_id" => source_issue.id, "criterion" => mapping.criterion_key,
        "target_revision" => target_revision, "recipe_version" => mapping.target_version,
        "recipe_digest" => mapping.target_digest, "mapping_id" => mapping.id,
        "outcome" => "observed", "recorded_at" => Time.current.iso8601,
        "measurement_attempt_id" => attempt.id, "measurement_status" => attempt.status,
        "measurement_result" => attempt.result, "measurement_failure_reason" => attempt.failure_reason,
        "measurement_executed_at" => attempt.executed_at.utc.iso8601(6),
        "environment" => { "mapping_environment_class" => mapping.environment_class,
                           "target_revision" => target_revision }
      } })
  end

  def with_env(overrides)
    previous = overrides.to_h { |key, _value| [ key, ENV[key] ] }
    overrides.each { |key, value| ENV[key] = value }
    yield
  ensure
    previous.each { |key, value| ENV[key] = value }
  end

  def create_verification_run(mapping:, pr: source_pr, merged_sha: pr.merged_commit_sha, outcome: "passed",
    status: nil, error: nil, issue: source_issue, generation: nil)
    status ||= outcome == "cancelled" ? "cancelled" : (outcome == "passed" ? "completed" : "failed")
    create(:agent_run, project: issue.project, issue:, agent_type: "internal_agent", goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL,
      synthetic: true, status:, completed_at: Time.current,
      source_pull_request_number: pr.github_number, base_commit_sha: merged_sha,
      closeout_mapping_id: mapping.id, closeout_criterion_key: mapping.criterion_key,
      closeout_recipe_version: mapping.target_version, closeout_recipe_digest: mapping.target_digest,
      closeout_verification_generation: generation || 0,
      verification_result: { "closeout_verification" => {
        "source_issue_id" => issue.id, "criterion" => mapping.criterion_key,
        "source_pr_number" => pr.github_number, "merged_commit_sha" => merged_sha,
        "recipe_version" => mapping.target_version, "recipe_digest" => mapping.target_digest,
        "mapping_id" => mapping.id, "outcome" => outcome, "recorded_at" => Time.current.iso8601,
        "error" => error, "generation" => generation
      }.compact })
  end

  def record_valid_receipt_digest(run)
    receipt = run.verification_result.fetch("closeout_verification").merge(
      "technical_evidence" => { "native" => { "exit_code" => 0, "stdout" => "verified", "stderr" => "" },
                                "cleanup" => { "completed" => true } }
    )
    run.update!(closeout_receipt_digest: described_class.receipt_digest(receipt),
      verification_result: { "closeout_verification" => receipt,
                             "closeout_verification_digest" => described_class.receipt_digest_for(receipt) })
    receipt
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "returns evidence for supplied verification runs" do
    source_pr
    persist_assessment!
    mapping = approve_mapping
    run = create_verification_run(mapping:)

    expect(described_class.records_for(source_issue, runs: [ run ])).to contain_exactly(
      include("verification_run_id" => run.id, "outcome" => "passed")
    )
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  context "with reviewed version-bound evidence" do
    let(:prepared_build) do
      build = create(:review_dependency_build, project:, status: "succeeded",
        receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" })
      build.update!(dependency_key: ReviewDependencyImages::Manifest.new(build.manifest).key)
      build
    end
    let(:prepared_image) do
      image = create(:agent_image, account: project.account, architecture: prepared_build.manifest.fetch("architecture"),
        provenance: { "review_dependencies" => prepared_build.manifest })
      prepared_build.update!(agent_image: image)
      image
    end

    def approve_version_mapping(environment_class: Rails.env.to_s, stage: "merged_revision", max_attempts: 1)
      StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue: source_issue, attributes: {
        criterion_key: "Merged evidence", stage:, phase: "release_deployment",
        target_shape: stage == "merged_revision" ? "source_pr_merged_revision" : "live_signal",
        execution_path: "technical_prerequisite", target_key: recipe.id, freshness_seconds: 60,
        environment_class:, retry_policy: { "max_attempts" => max_attempts, "evidence_validity" => "version_bound" }
      })
    end

    def version_receipt(mapping, generation: 0)
      run = create_verification_run(mapping:, generation:)
      receipt = run.verification_result.fetch("closeout_verification").merge(
        "environment" => { "mapping_environment_class" => mapping.environment_class },
        "technical_evidence" => { "checkout" => source_pr.merged_commit_sha,
                                  "tool_identity" => [], "tool_endpoints" => [], "tool_sidecars" => [],
                                  "mcp_identity" => [], "mcp_sidecars" => [],
                                  "native" => { "exit_code" => 0, "stdout" => "verified", "stderr" => "" },
                                  "cleanup" => { "completed" => true } })
      receipt["immutable_inputs"] = {
        "version" => 1, "contract" => "prepared_dependencies_v1",
        "run_id" => run.id, "mapping_id" => mapping.id, "mapping_revision" => mapping.revision,
        "recipe_digest" => mapping.target_digest, "target_revision" => source_pr.merged_commit_sha,
        "agent_image_id" => prepared_image.id, "build_id" => prepared_build.id,
        "dependency_key" => prepared_build.dependency_key, "manifest" => prepared_build.manifest.deep_dup,
        "image" => prepared_image.digest_reference, "local_image_id" => prepared_build.receipt.fetch("local_image_id"),
        "capability" => { "status" => "available", "bundle_exit_code" => 0, "native_load_exit_code" => 0,
                          "exit_code" => 0, "checked_at" => Time.current.utc.iso8601(6) }
      }
      receipt["recorded_at"] = Time.current.iso8601(6)
      receipt["generation"] = generation unless generation.zero?
      run.update!(completed_at: Time.current, closeout_environment: mapping.environment_class)
      store_version_receipt(run, receipt)
      run
    end

    def store_version_receipt(run, receipt)
      run.update!(verification_result: { "closeout_verification" => receipt,
        "closeout_verification_digest" => described_class.receipt_digest_for(receipt) })
    end

    def aged_record
      travel(2.days) { described_class.records_for(source_issue).sole }
    end

    before { persist_assessment! }

    it "bounds current auxiliary configuration reads across historical immutable observations" do
      reviewed = approve_version_mapping(max_attempts: 3)
      3.times { |generation| version_receipt(reviewed, generation:) }
      queries = []
      subscriber = ->(*args) { queries << ActiveSupport::Notifications::Event.new(*args).payload[:sql] }

      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        expect(described_class.records_for(source_issue)).not_to be_empty
      end

      expect(queries.grep(/FROM "project_service_containers"/).size).to be <= 1
      expect(queries.grep(/FROM "project_mcp_servers"/).size).to be <= 1
    end

    it "keeps unchanged revision-bound evidence current after wall-time expiry" do
      version_receipt(approve_version_mapping)

      expect(aged_record).to include("current" => true, "expires_at" => nil)
    end

    it "rejects version-bound approval without a reviewed environment identity" do
      expect { approve_version_mapping(environment_class: nil) }
        .to raise_error(StagedCloseoutAdoption::Error, /environment/)
    end

    it "keeps live observations time-bound" do
      expect { approve_version_mapping(stage: "live_environment") }
        .to raise_error(StagedCloseoutAdoption::Error, /merged revision/)
    end

    it "invalidates an aged receipt when its target changes" do
      version_receipt(approve_version_mapping)
      source_pr.update!(merged_commit_sha: "b" * 40)

      expect(aged_record).to include(
        "current" => false, "stale_reasons" => include("target_changed"))
    end

    it "invalidates an aged receipt when its reviewed recipe changes" do
      version_receipt(approve_version_mapping)
      recipe.update!(command: "bin/replaced-version-check")

      expect(aged_record).to include(
        "current" => false, "stale_reasons" => include("recipe_changed"))
    end

    it "invalidates an aged receipt with a missing environment binding" do
      run = version_receipt(approve_version_mapping)
      receipt = run.verification_result.fetch("closeout_verification").except("environment")
      run.update!(verification_result: { "closeout_verification" => receipt })

      expect(aged_record).to include(
        "current" => false, "stale_reasons" => include("environment_changed"))
    end

    it "refuses an aged sealed result without recorded immutable inputs" do
      run = version_receipt(approve_version_mapping)
      store_version_receipt(run, run.verification_result.fetch("closeout_verification").except("immutable_inputs"))

      expect(aged_record).to include("current" => false,
        "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    end

    it "invalidates an aged result when its recorded toolchain provenance changes" do
      version_receipt(approve_version_mapping)
      prepared_build.update!(manifest: prepared_build.manifest.merge("ruby_version" => "0.0.0"))

      expect(aged_record).to include("current" => false,
        "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    end

    it "invalidates an aged result when the dependency manifest is replaced" do
      version_receipt(approve_version_mapping)
      manifest = prepared_build.manifest.deep_dup
      manifest.fetch("inputs")["Gemfile.lock"] = "e" * 64
      prepared_build.update!(manifest:, dependency_key: ReviewDependencyImages::Manifest.new(manifest).key)
      prepared_image.update!(provenance: { "review_dependencies" => manifest })

      expect(aged_record).to include("current" => false,
        "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    end

    it "refuses a runtime image identity different from the verified build" do
      run = version_receipt(approve_version_mapping)
      receipt = run.verification_result.fetch("closeout_verification").deep_dup
      receipt.fetch("immutable_inputs")["local_image_id"] = "sha256:#{'f' * 64}"
      store_version_receipt(run, receipt)

      expect(aged_record).to include("current" => false,
        "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    end

    it "invalidates an aged result after its image provenance is revoked" do
      version_receipt(approve_version_mapping)
      prepared_image.block!(reason: "Prepared provenance revoked")

      expect(aged_record).to include("current" => false,
        "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    end

    it "refuses an observed checkout that differs from the immutable target" do
      run = version_receipt(approve_version_mapping)
      receipt = run.verification_result.fetch("closeout_verification").deep_dup
      receipt.fetch("technical_evidence")["checkout"] = "b" * 40
      store_version_receipt(run, receipt)

      expect(aged_record).to include("current" => false,
        "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    end

    it "refuses immutable provenance belonging to another project" do
      run = version_receipt(approve_version_mapping)
      other = create(:project, account: project.account)
      other_build = create(:review_dependency_build, project: other, status: "succeeded")
      receipt = run.verification_result.fetch("closeout_verification").deep_dup
      receipt.fetch("immutable_inputs")["build_id"] = other_build.id
      store_version_receipt(run, receipt)

      expect(aged_record).to include("current" => false,
        "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    end

    it "keeps unrecorded auxiliary service inputs unavailable" do
      run = version_receipt(approve_version_mapping)
      receipt = run.verification_result.fetch("closeout_verification").deep_dup
      receipt.fetch("technical_evidence")["services"] = { "container_ids" => { "database" => "fixture-container" } }
      store_version_receipt(run, receipt)

      expect(aged_record).to include("current" => false,
        "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    end

    def declared_empty_tools_receipt(run)
      receipt = run.verification_result.fetch("closeout_verification").deep_dup
      receipt.fetch("technical_evidence").merge!("tool_identity" => [], "tool_endpoints" => {}, "tool_sidecars" => {})
      receipt
    end

    it "accepts explicitly recorded empty tool collections" do
      run = version_receipt(approve_version_mapping)
      store_version_receipt(run, declared_empty_tools_receipt(run))

      expect(aged_record).to include("current" => true, "expires_at" => nil)
    end

    it "does not infer absent tools from a missing tool collection" do
      run = version_receipt(approve_version_mapping)
      receipt = declared_empty_tools_receipt(run)
      receipt.fetch("technical_evidence").delete("tool_sidecars")
      store_version_receipt(run, receipt)

      expect(aged_record).to include("current" => false,
        "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    end

    it "keeps an unrecorded declared tool unavailable even when no endpoints were recorded" do
      run = version_receipt(approve_version_mapping)
      receipt = declared_empty_tools_receipt(run)
      receipt.fetch("technical_evidence")["tool_identity"] = [ { "name" => "unrecorded", "image" => "fixture:latest" } ]
      store_version_receipt(run, receipt)

      expect(aged_record).to include("current" => false,
        "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    end
  end

  it "includes a passing terminal record keyed by criterion, PR, target SHA, and recipe version" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:, outcome: "passed")

    record = described_class.records_for(source_issue).first

    expect(record).to include("criterion_key" => "Merged evidence", "pr_number" => 42,
      "target_sha" => "a" * 40, "recipe_version" => mapping.target_version,
      "outcome" => "passed", "current" => true, "stale_reasons" => [])
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "rejects a mutated version-bound receipt" do
    persist_assessment!
    mapping = approve_mapping(retry_policy: {
      "max_attempts" => 1, "max_renewals" => 1
    })
    run = create_verification_run(mapping:, outcome: "passed")
    receipt = record_valid_receipt_digest(run)
    expect(described_class.records_for(source_issue).first).to include("current" => true)

    changed = receipt.deep_merge("technical_evidence" => { "native" => { "stdout" => "changed" } })
    run.update!(verification_result: { "closeout_verification" => changed })

    expect(described_class.records_for(source_issue).first).to include(
      "current" => false, "stale_reasons" => include("receipt_integrity_changed")
    )

    create(:agent_run, :completed, project:, issue: source_issue,
      pull_request_number: source_pr.github_number, result_commit_sha: "b" * 40)
    outcome = CloseoutVerifications::Admit.call(source_pr:, merge_commit_sha: source_pr.merged_commit_sha)

    expect(outcome).not_to be_admitted
    expect(outcome.reason).to eq("renewal_evidence_invalid")
  end

  def approve_default_mapping
    StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue: source_issue, attributes: {
      criterion_key: "Merged evidence", stage: "merged_revision", phase: "release_deployment",
      target_shape: "source_pr_merged_revision", execution_path: "technical_prerequisite",
      target_key: recipe.id, freshness_seconds: 60
    })
  end

  def record_receipt_digest_without_native_result(run)
    receipt = run.verification_result.fetch("closeout_verification")
    run.update!(closeout_receipt_digest: described_class.receipt_digest(receipt),
      verification_result: run.verification_result.merge("closeout_verification_digest" => described_class.receipt_digest_for(receipt)))
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "keeps a default-policy failure receipt without a native result usable" do
    persist_assessment!
    mapping = approve_default_mapping
    record_receipt_digest_without_native_result(create_verification_run(mapping:, outcome: "setup_failed"))

    expect(described_class.records_for(source_issue).sole).to include("current" => true, "stale_reasons" => [])
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "does not require immutable-input provenance for time-bound default evidence" do
    persist_assessment!
    mapping = approve_default_mapping
    run = create_verification_run(mapping:, outcome: "passed")
    receipt = run.verification_result.fetch("closeout_verification").merge("immutable_inputs" => { "build_id" => -1 })
    run.update!(closeout_receipt_digest: described_class.receipt_digest(receipt),
      verification_result: { "closeout_verification" => receipt,
                             "closeout_verification_digest" => described_class.receipt_digest_for(receipt) })

    expect(described_class.records_for(source_issue).sole).to include("current" => true, "stale_reasons" => [])
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020 STAGED-CLOSEOUT-ADOPTION-021
  it "renews expired default-policy evidence only when its receipt integrity was recorded" do
    persist_assessment!
    mapping = approve_default_mapping
    run = create_verification_run(mapping:, outcome: "passed")
    receipt = run.verification_result.fetch("closeout_verification")
      .merge("technical_evidence" => { "cleanup" => { "completed" => true } })
    run.update!(verification_result: { "closeout_verification" => receipt })
    create(:agent_run, :completed, project:, issue: source_issue,
      pull_request_number: source_pr.github_number, result_commit_sha: "b" * 40)

    travel 61.seconds do
      expect(described_class.records_for(source_issue).sole).to include("stale_reasons" => [ "verification_expired" ],
        "receipt_integrity_recorded" => false)
      expect(CloseoutVerifications::Admit.call(source_pr:, merge_commit_sha: source_pr.merged_commit_sha).reason)
        .to eq("renewal_evidence_invalid")

      record_valid_receipt_digest(run)
      expect(CloseoutVerifications::Admit.call(source_pr:, merge_commit_sha: source_pr.merged_commit_sha)).to be_admitted
    end
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "keeps evidence usable after a policy-only amendment to a one-shot mapping" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:, outcome: "passed")
    persist_assessment!
    expect(described_class.records_for(source_issue).sole).to include("current" => true)

    StagedCloseoutAdoption::PolicyAmendments.amend(mapping:, project:, actor: maintainer,
      retry_policy: CloseoutVerifications::RetryPolicy.default_policy)

    expect(mapping.policy_amendments.count).to eq(1)
    expect(described_class.records_for(source_issue).sole).to include("current" => true, "stale_reasons" => [])
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "keeps the legacy receipt digest stable when no stored digest exists" do
    persist_assessment!
    mapping = approve_mapping
    run = create_verification_run(mapping:, outcome: "passed")
    evidence = run.reload.verification_result.fetch("closeout_verification")

    expect(described_class.records_for(source_issue).sole.fetch("receipt_digest"))
      .to eq(Digest::SHA256.hexdigest(JSON.generate(evidence.except("recorded_at"))))
  end

  it "includes a failed record visibly without ever marking it satisfied" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:, outcome: "failed", error: "command exited 1")

    record = described_class.records_for(source_issue).first

    expect(record).to include("outcome" => "failed", "error" => "command exited 1", "current" => true)
    expect(record.keys).not_to include("satisfied")
  end

  it "includes an unavailable record visibly without treating it as satisfied" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:, outcome: "unavailable")

    record = described_class.records_for(source_issue).first

    expect(record).to include("outcome" => "unavailable", "current" => true)
  end

  it "excludes a non-terminal (running) record" do
    persist_assessment!
    mapping = approve_mapping
    run = create_verification_run(mapping:, outcome: "passed")
    run.update_columns(status: "running", completed_at: nil)

    expect(described_class.records_for(source_issue)).to be_empty
  end

  context "with valid receipts in two tenants" do
    let(:other_project) { create(:project) }
    let(:other_issue) { create(:issue, project: other_project, body: source_issue.body) }
    let(:run) do
      persist_assessment!
      create_verification_run(mapping: approve_mapping)
    end
    let(:other_run) do
      other_pr = create(:issue, :pull_request, project: other_project, github_number: 42,
        pr_review_phase: "merged", merged_commit_sha: "b" * 40)
      actor = create(:user, :owner, account: other_project.account)
      requirement = create(:pre_commit_requirement, project: other_project, account: other_project.account, enabled: true)
      FeatureFlags.enable!(:automation_phases, project: other_project)
      other_project.update!(automation_phase_settings: { "phases" => { "release_deployment" => true } })
      StagedCloseoutAdoption::Enroll.call(project: other_project, actor:, enabled: true)
      persist_assessment!(issue: other_issue)
      other_mapping = StagedCloseoutAdoption::Mappings.approve(project: other_project, actor:, issue: other_issue,
        attributes: { criterion_key: "Merged evidence", stage: "merged_revision", phase: "release_deployment",
                      target_shape: "source_pr_merged_revision", execution_path: "technical_prerequisite",
                      target_key: requirement.id, freshness_seconds: 60 })
      create_verification_run(mapping: other_mapping, pr: other_pr, issue: other_issue)
    end

    it "keeps each receipt with the issue and tenant that own it" do
      own_id = run.id
      other_id = other_run.id
      expect(other_project.account_id).not_to eq(project.account_id)
      TenantContext.with(project.account) do
        expect(described_class.records_for(source_issue)).to contain_exactly(include(
          "verification_run_id" => own_id, "source_issue_id" => source_issue.id, "current" => true))
        expect(described_class.records_for(other_issue)).to be_empty
      end
      TenantContext.with(other_project.account) do
        expect(described_class.records_for(other_issue)).to contain_exactly(include(
          "verification_run_id" => other_id, "source_issue_id" => other_issue.id, "current" => true))
        expect(described_class.records_for(source_issue)).to be_empty
      end
      packets = described_class.records_for_issues([ source_issue, other_issue ])
      expect(packets.fetch(source_issue.id)).to contain_exactly(include("verification_run_id" => own_id))
      expect(packets.fetch(other_issue.id)).to contain_exactly(include("verification_run_id" => other_id))
    end
  end

  it "keys distinct records by criterion when multiple mappings cover the same issue" do
    persist_assessment!(criterion_keys: %w[Merged\ evidence Second\ check])
    first_mapping = approve_mapping(criterion_key: "Merged evidence")
    second_mapping = approve_mapping(criterion_key: "Second check")
    create_verification_run(mapping: first_mapping, outcome: "passed")
    create_verification_run(mapping: second_mapping, outcome: "failed")

    records = described_class.records_for(source_issue)

    expect(records.map { |record| record["criterion_key"] }).to contain_exactly("Merged evidence", "Second check")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "resolves every mapping's effective allowance with one amendment query" do
    persist_assessment!(criterion_keys: %w[Merged\ evidence Second\ check])
    mappings = [ approve_mapping(criterion_key: "Merged evidence"), approve_mapping(criterion_key: "Second check") ]
    mappings.each { |mapping| create_verification_run(mapping:, outcome: "passed") }
    amendment_queries = []
    callback = lambda do |*, payload|
      next if payload[:name] == "SCHEMA"

      amendment_queries << payload[:sql] if payload[:sql].include?("staged_closeout_policy_amendments")
    end

    records = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.records_for(source_issue)
    end

    expect(records.size).to eq(2)
    expect(amendment_queries.size).to eq(1)
  end

  it "marks a record stale when the pinned mapping has since been revoked" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:, outcome: "passed")
    StagedCloseoutAdoption::Mappings.revoke(mapping:, project:, actor: maintainer, issue: source_issue, attributes: {})

    record = described_class.records_for(source_issue).first

    expect(record).to include("current" => false, "stale_reasons" => [ "mapping_revoked" ])
  end

  it "marks a record stale when the source PR's authoritative merge target has since changed" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:, outcome: "passed", merged_sha: "a" * 40)
    source_pr.update!(merged_commit_sha: "b" * 40)

    record = described_class.records_for(source_issue).first

    expect(record).to include("current" => false, "stale_reasons" => [ "target_changed" ])
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-012 PARTIAL-CLOSEOUT-057
  it "uses the trusted signal revision as the current target identity for live evidence" do
    persist_assessment!(criterion_keys: [ "Live evidence" ])
    mapping = approve_live_mapping
    run = create_live_verification_run(mapping:, target_revision: "live-revision-a")

    with_env("PAID_DEPLOYED_REVISION" => "live-revision-a") do
      expect(described_class.records_for(source_issue).sole).to include(
        "target_sha" => "live-revision-a", "current" => true, "stale_reasons" => [])
      expect(described_class.current_for_run?(run)).to be(true)
    end

    with_env("PAID_DEPLOYED_REVISION" => "live-revision-b") do
      expect(described_class.records_for(source_issue).sole).to include(
        "target_sha" => "live-revision-a", "current" => false, "stale_reasons" => [ "target_changed" ])
      expect(described_class.current_for_run?(run)).to be(false)
    end
  end

  it "marks a record stale when the issue's approved intent has since changed" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:, outcome: "passed")
    source_issue.update!(body: "## Acceptance\n- Merged evidence\n- A new criterion")

    record = described_class.records_for(source_issue).first

    expect(record).to include("current" => false, "stale_reasons" => [ "intent_changed" ])
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "retains every current distinct criterion beyond the historical packet limit" do
    criterion_keys = (1..9).map { |n| "Criterion #{n}" }
    persist_assessment!(criterion_keys:)
    # Every mapping is reviewed against the still-fresh assessment before any
    # verification evidence exists; once the first terminal result is
    # recorded it joins the source revision and would otherwise stale out a
    # not-yet-approved later mapping (the same guard #approve always enforced).
    mappings = criterion_keys.map { |key| approve_mapping(criterion_key: key) }
    mappings.each { |mapping| create_verification_run(mapping:, outcome: "passed") }

    records = described_class.records_for(source_issue)

    expect(records.map { |record| record["criterion_key"] }).to eq(criterion_keys)
    expect(records).to all(include("current" => true))
    expect(described_class.audit_ready_records?(records)).to be(true)
  end

  it "produces a stable revision across replayed reads within the reviewed freshness window" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:, outcome: "passed")

    first = described_class.revision_for(source_issue)
    travel 5.seconds do
      second = described_class.revision_for(source_issue, records: described_class.records_for(source_issue))
      expect(second).to eq(first)
    end
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "keeps failed terminal retries visible after a later retry passes" do
    persist_assessment!
    mapping = approve_mapping
    failed_run = create_verification_run(mapping:, outcome: "failed", merged_sha: "a" * 40)
    before_revision = described_class.revision_for(source_issue)

    passed_run = create_verification_run(mapping:, outcome: "passed", merged_sha: "b" * 40)

    expect(described_class.revision_for(source_issue)).not_to eq(before_revision)
    expect(described_class.records_for(source_issue)).to contain_exactly(
      include("verification_run_id" => failed_run.id, "outcome" => "failed", "target_sha" => "a" * 40),
      include("verification_run_id" => passed_run.id, "outcome" => "passed", "target_sha" => "b" * 40)
    )
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "marks an unavailable authoritative merge target stale" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:)
    source_pr.update!(merged_commit_sha: nil)

    expect(described_class.records_for(source_issue).first).to include("current" => false)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "revalidates the actual recipe instead of comparing two old snapshots" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:)
    recipe.update!(command: "bin/replaced-check")

    expect(described_class.records_for(source_issue).first).to include("current" => false)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "rejects a criterion that does not match the reviewed mapping" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:).update_column(:closeout_criterion_key, "Other criterion")

    expect(described_class.records_for(source_issue).first).to include("current" => false)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "includes primary run provenance and bounded command results" do
    persist_assessment!
    mapping = approve_mapping
    run = create_verification_run(mapping:)
    receipt = run.verification_result.fetch("closeout_verification").merge(
      "command" => "bin/reviewed-check", "technical_evidence" => {
        "native" => { "stdout" => "Verified fixture", "stderr" => "", "exit_code" => 0 },
        "cleanup" => { "completed" => true }
      })
    run.update!(verification_result: { "closeout_verification" => receipt })

    record = described_class.records_for(source_issue).first

    expect(record).to include("verification_run_id" => run.id, "command" => "bin/reviewed-check")
    expect(record.fetch("native")).to include("exit_code" => 0, "stdout" => "Verified fixture")
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "changes the revision when an omitted criterion loses its reviewed mapping" do
    stub_const("#{described_class}::MAX_HISTORY_RECORDS", 1)
    persist_assessment!(criterion_keys: [ "Merged evidence", "Second check" ])
    mappings = [ "Merged evidence", "Second check" ].map { |key| approve_mapping(criterion_key: key) }
    mappings.each { |mapping| create_verification_run(mapping:) }
    before_revision = described_class.revision_for(source_issue)
    StagedCloseoutAdoption::Mappings.revoke(mapping: mappings.first, project:, actor: maintainer,
      issue: source_issue, attributes: {})

    expect(described_class.revision_for(source_issue)).not_to eq(before_revision)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "retains a newly superseding result when its criterion was previously capped" do
    criterion_keys = (1..9).map { |n| "Criterion #{n}" }
    persist_assessment!(criterion_keys:)
    mappings = criterion_keys.map { |key| approve_mapping(criterion_key: key) }
    mappings.each { |mapping| create_verification_run(mapping:, outcome: "passed") }
    before_revision = described_class.revision_for(source_issue)

    source_pr.update!(merged_commit_sha: "b" * 40)
    replay = create_verification_run(mapping: mappings.first, merged_sha: source_pr.merged_commit_sha,
      outcome: "failed", error: "new terminal result")

    records = described_class.records_for(source_issue)
    expect(records.map { |record| record["criterion_key"] }).to eq(criterion_keys.drop(1) + [ criterion_keys.first ])
    expect(described_class.current_for_run?(replay)).to be(true)
    expect(records.last).to include("verification_run_id" => replay.id, "outcome" => "failed", "error" => "new terminal result", "current" => true)
    expect(described_class.revision_for(source_issue, records:)).not_to eq(before_revision)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "keeps bounded stale retry history without omitting current criteria" do
    persist_assessment!(criterion_keys: [ "Merged evidence", "Second check" ])
    first_mapping = approve_mapping(criterion_key: "Merged evidence")
    second_mapping = approve_mapping(criterion_key: "Second check")
    create_verification_run(mapping: first_mapping, outcome: "failed")
    source_pr.update!(merged_commit_sha: "b" * 40)
    create_verification_run(mapping: first_mapping, outcome: "passed", merged_sha: source_pr.merged_commit_sha)
    create_verification_run(mapping: second_mapping, outcome: "passed", merged_sha: source_pr.merged_commit_sha)

    records = described_class.records_for(source_issue)

    expect(records.select { |record| record["current"] }.map { |record| record["criterion_key"] })
      .to contain_exactly("Merged evidence", "Second check")
    expect(records).to include(include("outcome" => "failed", "current" => false))
    expect(described_class.audit_ready_records?(records)).to be(true)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "marks an overfull current-criterion page incomplete without treating omitted proof as success" do
    stub_const("#{described_class}::MAX_CURRENT_RECORDS", 1)
    persist_assessment!(criterion_keys: [ "Merged evidence", "Second check" ])
    mappings = [ "Merged evidence", "Second check" ].map { |key| approve_mapping(criterion_key: key) }
    mappings.each { |mapping| create_verification_run(mapping:) }

    records = described_class.records_for(source_issue)

    expect(records.size).to eq(1)
    expect(records.first).to include("omitted_current_record_count" => 1, "omitted_current_criteria" => [ "Merged evidence" ])
    expect(described_class.audit_ready_records?(records)).to be(false)
  end

  %w[failed unavailable cancelled passed].each do |prior_outcome|
    # @spec PARTIAL-CLOSEOUT-057
    it "retains a superseded #{prior_outcome} terminal record as stale history" do
      persist_assessment!
      mapping = approve_mapping
      prior = create_verification_run(mapping:, outcome: prior_outcome)
      source_pr.update!(merged_commit_sha: "b" * 40)
      latest = create_verification_run(mapping:, outcome: prior_outcome == "passed" ? "failed" : "passed")

      records = described_class.records_for(source_issue)

      expect(records.size).to eq(2)
      expect(records.first).to include("verification_run_id" => prior.id, "outcome" => prior_outcome, "current" => false)
      expect(records.first.fetch("stale_reasons")).to include("superseded_result")
      expect(records.last).to include("verification_run_id" => latest.id, "current" => true)
      expect(described_class.current_for_run?(prior)).to be(false)
    end
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "expires a passing result and invalidates its evidence revision after the reviewed window" do
    persist_assessment!
    mapping = approve_mapping
    run = create_verification_run(mapping:)
    initial_revision = described_class.revision_for(source_issue)

    travel (mapping.freshness_seconds + 1).seconds do
      record = described_class.records_for(source_issue).sole
      expect(record).to include("current" => false)
      expect(record.fetch("stale_reasons")).to include("verification_expired")
      expect(Time.iso8601(record.fetch("expires_at"))).to be_within(0.001).of(run.completed_at + mapping.freshness_seconds)
      expect(described_class.revision_for(source_issue)).not_to eq(initial_revision)
      expect(described_class.current_for_run?(run)).to be(false)
    end
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "cannot treat a result with no authoritative completion time as current" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:).update_column(:completed_at, nil)

    record = described_class.records_for(source_issue).sole
    expect(record).to include("current" => false)
    expect(record.fetch("stale_reasons")).to include("verification_time_unavailable")
  end


  # @spec PARTIAL-CLOSEOUT-057
  it "cannot treat a future completion time as current evidence" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:).update_column(:completed_at, 2.minutes.from_now)

    record = described_class.records_for(source_issue).sole
    expect(record).to include("current" => false)
    expect(record.fetch("stale_reasons")).to include("verification_time_in_future")
  end

  [
    [ "complete exact-bound capture", "x" * 20_000, false, false ],
    [ "legacy capture at the bound", "x" * 20_000, nil, true ],
    [ "explicit capture truncation below the bound", "x" * 19_999, true, true ],
    [ "multibyte projection overflow", "€" * 6_667, false, true ]
  ].each do |description, stdout, capture_truncated, incomplete|
    # @spec PARTIAL-CLOSEOUT-057
    it "preserves honest coverage for #{description}" do
      persist_assessment!
      mapping = approve_mapping
      run = create_verification_run(mapping:)
      native = { "stdout" => stdout, "stderr" => "", "exit_code" => 0 }
      native["output_truncated"] = capture_truncated unless capture_truncated.nil?
      receipt = run.verification_result.fetch("closeout_verification").merge("technical_evidence" => { "native" => native })
      run.update!(verification_result: { "closeout_verification" => receipt })

      record = described_class.records_for(source_issue).first

      expect(record.fetch("evidence_truncated")).to eq(incomplete)
      expect(record.dig("native", "stdout").bytesize).to be <= 20_000
      expect(record.dig("native", "stdout").valid_encoding?).to be(true)
      expect(described_class.audit_ready_records?([ record ])).to eq(!incomplete)
    end
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "keeps the trusted measurement result bound independent of native output" do
    persist_assessment!(criterion_keys: [ "Live evidence" ])
    mapping = approve_live_mapping
    run = create_live_verification_run(mapping:, target_revision: "live-revision-a")
    result = { "details" => "x" * 2_001 }
    run.closeout_measurement_attempt.update!(result:)
    receipt = run.verification_result.fetch("closeout_verification").merge("measurement_result" => result)
    run.update!(verification_result: { "closeout_verification" => receipt })

    with_env("PAID_DEPLOYED_REVISION" => "live-revision-a") do
      record = described_class.records_for(source_issue).sole
      expect(record.fetch("measurement_result").bytesize).to be <= 2_000
      expect(record.fetch("evidence_truncated")).to be(true)
    end
  end

  context "with collected hosted CI evidence" do
    let(:hosted_mapping) do
      source_pr
      persist_assessment!
      target = CloseoutVerifications::HostedCiContract.build(repository: project.full_name,
        workflow_path: ".github/workflows/ci.yml", workflow_id: 123, definition_sha: "c" * 40,
        implementation_digest: CloseoutVerifications::HostedCiContract.implementation_digest)
      allow(CloseoutVerifications::HostedCiContract).to receive(:resolve).and_return(target)
      StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue: source_issue, attributes: {
        criterion_key: "Merged evidence", stage: "merged_revision", phase: "release_deployment",
        target_shape: "source_pr_merged_revision", execution_path: "hosted_ci",
        target_key: ".github/workflows/ci.yml", freshness_seconds: 60, retry_policy: { "max_attempts" => 3 }
      })
    end
    let(:hosted_payload) do
      { "kind" => "hosted_ci", "environment" => "github_actions", "provider_outcome" => "success",
        "coverage_outcome" => "complete",
        "workflow" => { "repository" => project.full_name, "path" => ".github/workflows/ci.yml", "workflow_id" => 123,
          "run_id" => 51, "attempt" => 2, "expected_head_sha" => "b" * 40, "profile" => "paid_rspec_full_v1" },
        "summary" => { "scope" => "full", "shard_count" => 5, "example_count" => 12,
          "passed_example_count" => 12, "pending_count" => 0, "failed_example_count" => 0,
          "errors_outside_of_examples_count" => 0, "report_coverage_complete" => true,
          "execution_authority_verified" => true, "coverage_indices" => [ 0, 1, 2, 3, 4 ],
          "full_rspec_execution_complete" => true, "context" => { "event_name" => "pull_request",
            "run_id" => "51", "attempt" => "2", "candidate_sha" => "e" * 40, "pr_head_sha" => "b" * 40,
            "base_sha" => "f" * 40, "policy_sha" => "f" * 40, "base_ref" => "main", "pr_number" => "42" } },
        "jobs" => CloseoutVerifications::CollectHostedCi::JOB_STEPS.keys.each_with_index.map do |name, index|
          { "id" => 100 + index, "name" => name, "status" => "completed", "conclusion" => "success" }
        end,
        "artifacts" => CloseoutVerifications::CollectHostedCi::ARTIFACT_NAMES.each_with_index.map do |name, index|
          { "id" => 200 + index, "name" => name, "digest" => "sha256:#{'d' * 64}", "size_in_bytes" => 100 }
        end }
    end

    def create_hosted_verification(pr: source_pr, generation: 0)
      run = create_verification_run(mapping: hosted_mapping, pr:, generation:)
      evidence = run.verification_result.fetch("closeout_verification").merge(
        "hosted_ci" => hosted_payload, "hosted_observed_at" => Time.current.utc.iso8601(6),
        "environment" => { "mapping_environment_class" => "github_actions" })
      run.update!(completed_at: Time.current, closeout_environment: "github_actions", expected_remote_head_sha: "b" * 40,
        external_metadata: { "closeout_verification" => { "hosted_ci" => {
          "run_id" => 51, "attempt" => 2, "expected_head_sha" => "b" * 40, "base_ref" => "main"
        } } }, verification_result: { "closeout_verification" => evidence })
      run
    end

    # @spec HOSTED-CI-EVIDENCE-007 HOSTED-CI-EVIDENCE-008 HOSTED-CI-EVIDENCE-011
    it "projects a bounded provider snapshot without provider I/O or fabricated native output" do
      create_hosted_verification
      expect(CloseoutVerifications::HostedCiContract).not_to receive(:resolve)

      record = described_class.records_for(source_issue).sole
      expect(record).to include("kind" => "hosted_ci", "current" => true,
        "environment" => { "mapping_environment_class" => "github_actions", "provider" => "github_actions" })
      expect(record.fetch("hosted_ci").fetch("summary")).to include("example_count" => 12)
      expect(record).not_to have_key("native")
    end

    # @spec HOSTED-CI-EVIDENCE-005 HOSTED-CI-EVIDENCE-007
    it "does not project a partial collection as a current passing execution" do
      hosted_payload["coverage_outcome"] = "partial"
      hosted_payload.fetch("summary")["full_rspec_execution_complete"] = false
      create_hosted_verification

      record = described_class.records_for(source_issue).sole
      expect(record.fetch("current")).to be(false)
      expect(record.fetch("stale_reasons")).to include("hosted_coverage_incomplete")
    end

    # @spec HOSTED-CI-EVIDENCE-007
    it "expires the provider observation instead of renewing it from wrapper completion time" do
      run = create_hosted_verification
      evidence = run.verification_result.fetch("closeout_verification")
      evidence["hosted_observed_at"] = 61.seconds.ago.utc.iso8601(6)
      run.update!(verification_result: { "closeout_verification" => evidence })

      record = described_class.records_for(source_issue).sole
      expect(record.fetch("current")).to be(false)
      expect(record.fetch("stale_reasons")).to include("hosted_observation_expired")
    end

    # @spec HOSTED-CI-EVIDENCE-009
    it "keeps the semantic evidence revision stable across duplicate wrapper deliveries" do
      create_hosted_verification
      original = described_class.revision_for(source_issue)
      create_hosted_verification(generation: 1)

      expect(described_class.revision_for(source_issue)).to eq(original)
      expect(described_class.records_for(source_issue).size).to eq(1)
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-007
    it "does not let a wrong-target wrapper supersede a retained hosted proof" do
      original = create_hosted_verification
      other_pr = create(:issue, :pull_request, project:, github_number: 43,
        pr_review_phase: "merged", merged_commit_sha: "d" * 40)
      create_hosted_verification(pr: other_pr)

      records = described_class.records_for(source_issue)
      expect(records.find { |record| record["verification_run_id"] == original.id }.fetch("current")).to be(true)
      expect(records.find { |record| record["pr_number"] == 43 }.fetch("current")).to be(false)
    end

    # @spec HOSTED-CI-EVIDENCE-009
    it "does not mint an evidence revision when provider job or artifact order changes" do
      create_hosted_verification
      original = described_class.revision_for(source_issue)
      hosted_payload.fetch("jobs").reverse!
      hosted_payload.fetch("artifacts").reverse!
      create_hosted_verification(generation: 1)

      expect(described_class.revision_for(source_issue)).to eq(original)
    end

    # @spec HOSTED-CI-EVIDENCE-007 HOSTED-CI-EVIDENCE-011
    it "invalidates a snapshot when the loaded proof no longer matches its reviewed digest" do
      create_hosted_verification
      stub_const("CloseoutVerifications::HostedCiEvidence::IMPLEMENTATION_SHA256", "0" * 64)
      expect(CloseoutVerifications::HostedCiContract).not_to receive(:resolve)

      record = described_class.records_for(source_issue).sole
      expect(record.fetch("current")).to be(false)
      expect(record.fetch("stale_reasons")).to include("hosted_proof_changed")
    end

    # @spec HOSTED-CI-EVIDENCE-006 HOSTED-CI-EVIDENCE-008
    it "bounds oversized primary snapshots without destroying the retained original" do
      hosted_payload.fetch("jobs").first["name"] = "x" * 40_000
      run = create_hosted_verification

      record = described_class.records_for(source_issue).sole
      expect(record).to include("current" => false, "evidence_truncated" => true)
      expect(record.fetch("stale_reasons")).to include("hosted_evidence_truncated")
      expect(run.reload.verification_result.dig("closeout_verification", "hosted_ci", "jobs").first.fetch("name").bytesize).to eq(40_000)
    end

    # @spec HOSTED-CI-EVIDENCE-007 HOSTED-CI-EVIDENCE-008
    it "allows a verified hosted snapshot through the structural gate without inventing native cleanup" do
      create_hosted_verification

      expect(CloseoutVerifications::ClosureReadiness.call(issue: source_issue, criteria: [ "Merged evidence" ])).to be_ready
      expect(source_issue.reload.github_state).to eq("open")
    end

    # @spec HOSTED-CI-EVIDENCE-008 HOSTED-CI-EVIDENCE-009
    it "admits only one ordinary report-only audit for duplicate hosted observations" do
      project.update!(auto_pick_enabled: true, created_by: maintainer)
      source_issue.update!(paid_state: "completed")
      source_pr.update!(parent_issue: source_issue, github_state: "closed")
      hosted_mapping
      assessment = source_issue.agent_runs.where("reconciliation ? 'assessment'").order(:id).last
      assessment.update!(goal: "analyze_issue", result_commit_sha: nil, pull_request_number: nil, pull_request_url: nil)
      create_hosted_verification
      original = PartialCloseouts::Assessment.source_revision_for(source_issue)
      PartialCloseouts::AutoAudit.call(issue: source_issue)
      create_hosted_verification(generation: 1)
      PartialCloseouts::AutoAudit.call(issue: source_issue)

      requests = IssueContinuationRequest.where(issue: source_issue)
        .where("evidence->>'continuation_mode' = ?", "acceptance_audit")
      expect(requests.count).to eq(1)
      expect(AgentRun.find_by!(continuation_request_id: requests.sole.id).goal).to eq("analyze_issue")
      expect(PartialCloseouts::Assessment.source_revision_for(source_issue)).to eq(original)
      expect(assessment.reload.reconciliation.dig("assessment", "criteria").map { |criterion| criterion["state"] }).to eq([ "unmet" ])
      expect(source_issue.reload.github_state).to eq("open")
    end
  end
end
