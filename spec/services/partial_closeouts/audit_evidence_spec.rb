# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::AuditEvidence do
  let(:project) { create(:project) }
  let(:maintainer) { create(:user, :owner, account: project.account) }
  let(:issue) { create(:issue, project:, body: "## Acceptance\n- Merged evidence") }
  let(:source_pr) do
    create(:issue, :pull_request, project:, github_number: 42, parent_issue: issue,
      pr_review_phase: "merged", merged_commit_sha: "a" * 40)
  end
  let!(:recipe) { create(:pre_commit_requirement, project:, account: project.account, enabled: true) }
  let(:agent_run) { create(:agent_run, :completed, project:, issue:) }

  before do
    FeatureFlags.enable!(:automation_phases, project:)
    project.update!(automation_phase_settings: { "phases" => { "release_deployment" => true } })
    StagedCloseoutAdoption::Enroll.call(project:, actor: maintainer, enabled: true)
  end

  def persist_assessment!(criterion_keys: [ "Merged evidence" ])
    create(:agent_run, :completed, project:, issue:, reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "criteria" => criterion_keys.map { |key| { "criterion" => key, "state" => "unmet" } }, "gaps" => []
    } })
  end

  def approve_mapping(criterion_key: "Merged evidence")
    StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue:, attributes: {
      criterion_key:, stage: "merged_revision", phase: "release_deployment",
      target_shape: "source_pr_merged_revision", execution_path: "technical_prerequisite",
      target_key: recipe.id, freshness_seconds: 60
    })
  end

  def create_verification_run(mapping:, outcome: "passed")
    status = outcome == "passed" ? "completed" : "failed"
    create(:agent_run, project:, issue:, agent_type: "internal_agent", goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL,
      synthetic: true, status:, completed_at: Time.current,
      source_pull_request_number: source_pr.github_number, base_commit_sha: source_pr.merged_commit_sha,
      closeout_mapping_id: mapping.id, closeout_criterion_key: mapping.criterion_key,
      closeout_recipe_version: mapping.target_version, closeout_recipe_digest: mapping.target_digest,
      verification_result: { "closeout_verification" => {
        "source_issue_id" => issue.id, "criterion" => mapping.criterion_key,
        "source_pr_number" => source_pr.github_number, "merged_commit_sha" => source_pr.merged_commit_sha,
        "recipe_version" => mapping.target_version, "recipe_digest" => mapping.target_digest,
        "mapping_id" => mapping.id, "outcome" => outcome, "recorded_at" => Time.current.iso8601
      } })
  end

  # @spec PARTIAL-CLOSEOUT-057
  # @spec EXCEPTION-NOTIFY-005
  it "keeps legacy incident provenance in the bounded audit packet" do
    create(:exception_incident, account: project.account, project:, github_issue_number: issue.github_number,
      exception_class: "Net::ReadTimeout", message: "collector timed out")

    packet = JSON.parse(described_class.call(issue:, agent_run:))

    expect(packet.dig("source_issue", "exception_incident")).to include(
      "exception_class" => "Net::ReadTimeout", "message" => "collector timed out"
    )
  end

  # @spec PARTIAL-CLOSEOUT-074
  it "supplies the repository-qualified authoritative merge separately from reviewed and producer revisions" do
    source_pr.update!(last_scanned_head_sha: "b" * 40)
    producer = create(:agent_run, :completed, project:, issue:, goal: "create_pr",
      pull_request_number: source_pr.github_number, pull_request_url: source_pr.github_url,
      result_commit_sha: "c" * 40)

    packet = JSON.parse(described_class.call(issue:, agent_run:))
    delivery = packet.fetch("merged_prs").sole

    expect(delivery.fetch("authoritative_delivery")).to eq(
      "status" => "confirmed", "repository" => project.full_name,
      "pull_request_number" => source_pr.github_number, "merge_commit_sha" => source_pr.merged_commit_sha
    )
    expect(delivery).to include("reviewed_head_sha" => "b" * 40,
      "producer_result_commit_sha" => producer.result_commit_sha)
  end

  # @spec PARTIAL-CLOSEOUT-074
  it "keeps a missing normal delivery revision explicitly unknown" do
    source_pr.update!(merged_commit_sha: nil)

    delivery = JSON.parse(described_class.call(issue:, agent_run:)).fetch("merged_prs").sole

    expect(delivery.fetch("authoritative_delivery")).to include(
      "status" => "unknown", "reason" => "merged_revision_unavailable")
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "includes matching terminal closeout_verification evidence in the bounded audit packet" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:, outcome: "passed")

    packet = JSON.parse(described_class.call(issue:, agent_run:))

    expect(packet.fetch("closeout_verifications")).to contain_exactly(
      hash_including("criterion_key" => "Merged evidence", "pr_number" => 42, "outcome" => "passed", "current" => true)
    )
  end

  # @spec PARTIAL-CLOSEOUT-069
  it "supplies a complete merged PR description once beyond the former prefix limit" do
    source_pr.update!(body: "a" * 6_001)

    builder = described_class.new(issue:, agent_run:)
    packet = JSON.parse(builder.call)
    delivery = packet.fetch("merged_prs").first

    expect(delivery.fetch("body")).to eq(source_pr.body)
    expect(delivery).not_to have_key("body_chunks")
    expect(delivery.fetch("body_digest")).to eq(Digest::SHA256.hexdigest(source_pr.body))
    expect(builder.coverage).to include("complete" => true)
  end

  # @spec PARTIAL-CLOSEOUT-069
  it "identifies a merged PR body when its finite description limit is exhausted" do
    source_pr.update!(body: "a" * 72_001)

    builder = described_class.new(issue:, agent_run:)
    builder.call

    expect(builder.coverage).to include("complete" => false)
    expect(builder.coverage.fetch("reasons")).to include("merged_pr_body_truncated")
    expect(builder.coverage.fetch("components")).to include(
      hash_including("kind" => "merged_pr_body", "pr_number" => source_pr.github_number,
        "status" => "truncated", "recovery_owner" => "paid")
    )
  end

  # @spec PARTIAL-CLOSEOUT-069
  it "keeps a merged PR description just below the finite limit complete" do
    source_pr.update!(body: "a" * 71_999)

    builder = described_class.new(issue:, agent_run:)
    packet = JSON.parse(builder.call)

    expect(packet.fetch("merged_prs").first.fetch("body")).to eq(source_pr.body)
    expect(builder.coverage).to include("complete" => true)
  end

  # @spec PARTIAL-CLOSEOUT-069
  it "does not retrieve a same-number PR body from another tenant" do
    other_project = create(:project)
    create(:issue, :pull_request, project: other_project, github_number: source_pr.github_number,
      github_html_url: source_pr.github_html_url, pr_review_phase: "merged", body: "Other tenant evidence")
    source_pr.update!(body: "Source tenant evidence")

    packet = JSON.parse(described_class.call(issue:, agent_run:))

    expect(packet.fetch("merged_prs").first.fetch("body")).to eq("Source tenant evidence")
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "hands every current distinct criterion beyond the history limit to the audit" do
    criterion_keys = (1..9).map { |number| "Criterion #{number}" }
    persist_assessment!(criterion_keys:)
    mappings = criterion_keys.map { |key| approve_mapping(criterion_key: key) }
    mappings.each { |mapping| create_verification_run(mapping:) }

    builder = described_class.new(issue:, agent_run:)
    packet = JSON.parse(builder.call)

    expect(packet.fetch("closeout_verifications").map { |record| record.fetch("criterion_key") }).to eq(criterion_keys)
    expect(builder.coverage).to include("complete" => true)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "keeps a failed closeout_verification result visible without representing it as satisfied" do
    persist_assessment!
    mapping = approve_mapping
    create_verification_run(mapping:, outcome: "failed")

    packet = JSON.parse(described_class.call(issue:, agent_run:))
    record = packet.fetch("closeout_verifications").first

    expect(record).to include("outcome" => "failed")
    expect(record.keys).not_to include("satisfied")
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "changes the audit's source revision when new closeout_verification evidence appears" do
    persist_assessment!
    revision_before = described_class.new(issue:, agent_run:).tap(&:call).source_revision

    mapping = approve_mapping
    create_verification_run(mapping:, outcome: "passed")

    revision_after = described_class.new(issue:, agent_run:).tap(&:call).source_revision

    expect(revision_after).not_to eq(revision_before)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "does not include a closeout_verification record scoped to a different issue" do
    persist_assessment!
    create_other_issue_verification!

    packet = JSON.parse(described_class.call(issue:, agent_run:))

    expect(packet.fetch("closeout_verifications")).to be_empty
  end

  def create_other_issue_verification!
    other_issue = create(:issue, project:, body: "## Acceptance\n- Merged evidence")
    other_pr = create(:issue, :pull_request, project:, github_number: 43, parent_issue: other_issue,
      pr_review_phase: "merged", merged_commit_sha: "b" * 40)
    create(:agent_run, :completed, project:, issue: other_issue, reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(other_issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(other_issue),
      "criteria" => [ { "criterion" => "Merged evidence", "state" => "unmet" } ], "gaps" => []
    } })
    other_mapping = StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue: other_issue, attributes: {
      criterion_key: "Merged evidence", stage: "merged_revision", phase: "release_deployment",
      target_shape: "source_pr_merged_revision", execution_path: "technical_prerequisite",
      target_key: recipe.id, freshness_seconds: 60
    })
    create(:agent_run, project:, issue: other_issue, agent_type: "internal_agent", goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL,
      synthetic: true, status: "completed", completed_at: Time.current,
      source_pull_request_number: other_pr.github_number, base_commit_sha: other_pr.merged_commit_sha,
      closeout_mapping_id: other_mapping.id, closeout_criterion_key: other_mapping.criterion_key,
      closeout_recipe_version: other_mapping.target_version, closeout_recipe_digest: other_mapping.target_digest,
      verification_result: { "closeout_verification" => { "outcome" => "passed" } })
  end
  # @spec PARTIAL-CLOSEOUT-057
  it "marks the audit input incomplete when current verification criteria exceed the page bound" do
    stub_const("CloseoutVerifications::Evidence::MAX_CURRENT_RECORDS", 1)
    persist_assessment!(criterion_keys: [ "Merged evidence", "Second check" ])
    mappings = [ "Merged evidence", "Second check" ].map { |key| approve_mapping(criterion_key: key) }
    mappings.each { |mapping| create_verification_run(mapping:) }
    builder = described_class.new(issue:, agent_run:)
    packet = JSON.parse(builder.call)

    expect(packet.fetch("closeout_verifications").size).to eq(1)
    expect(builder.coverage).to include("complete" => false)
    expect(builder.coverage.fetch("reasons")).to include("closeout_verification_current_criteria_omitted")
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "marks the audit input incomplete when primary verification output is truncated" do
    persist_assessment!
    mapping = approve_mapping
    run = create_verification_run(mapping:)
    receipt = run.verification_result.fetch("closeout_verification").merge("technical_evidence" => {
      "native" => { "stdout" => "x" * 30_000, "exit_code" => 0 }
    })
    run.update!(verification_result: { "closeout_verification" => receipt })
    builder = described_class.new(issue:, agent_run:)
    packet = JSON.parse(builder.call)

    expect(packet.fetch("closeout_verifications").first.dig("native", "stdout").bytesize).to be <= 20_000
    expect(builder.coverage).to include("complete" => false)
  end

  # @spec PARTIAL-CLOSEOUT-057
  it "carries complete retained native output beyond the measurement bound without changing the receipt" do
    persist_assessment!
    mapping = approve_mapping
    run = create_verification_run(mapping:)
    receipt = run.verification_result.fetch("closeout_verification").merge("technical_evidence" => {
      "native" => { "stdout" => "322 examples, 0 failures", "stderr" => "warning\n" * 1_000, "exit_code" => 0 }
    })
    run.update!(verification_result: { "closeout_verification" => receipt })
    builder = described_class.new(issue:, agent_run:)
    old_records = CloseoutVerifications::Evidence.records_for(issue)
    old_records.first["native"]["stderr"] = receipt.dig("technical_evidence", "native", "stderr").byteslice(0, 2_000)
    old_records.first["evidence_truncated"] = true
    old_revision = PartialCloseouts::Assessment.source_revision_for(issue, closeout_verification_evidence: old_records)

    record = JSON.parse(builder.call).fetch("closeout_verifications").first

    expect(record.fetch("native")).to eq(receipt.dig("technical_evidence", "native"))
    expect(record.fetch("evidence_truncated")).to be(false)
    expect(builder.coverage.fetch("complete")).to be(true)
    expect(builder.source_revision).not_to eq(old_revision)
    expect(run.reload.verification_result.fetch("closeout_verification")).to eq(receipt)
  end
end
