# frozen_string_literal: true

require "rails_helper"

RSpec.describe StagedCloseoutAdoption::Mappings do
  # @spec PARTIAL-CLOSEOUT-059
  let(:attributes) do
    { criterion_key: "The report renders", stage: "pre_merge", phase: "coding", target_shape: "source_pr_head",
      execution_path: "technical_prerequisite", target_key: recipe.id, freshness_seconds: 3600, retry_policy: { "max_attempts" => 1 } }
  end
  let!(:recipe) { create(:pre_commit_requirement, project:, account: project.account, enabled: true) }
  let(:issue) { create(:issue, project:) }
  let(:maintainer) { create(:user, :owner, account: project.account) }
  let(:project) { create(:project) }

  before do
    StagedCloseoutAdoption::Enroll.call(project:, actor: maintainer, enabled: true)
    create(:agent_run, :completed, project:, issue:, reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "criteria" => [ { "criterion" => "The report renders", "state" => "unmet" } ], "gaps" => []
    } })
  end

  context "with reviewed hosted CI evidence" do
    let!(:source_pr) do
      create(:issue, :pull_request, project:, parent_issue: issue, github_state: "closed", pr_review_phase: "merged",
        last_scanned_head_sha: "c" * 40, merged_commit_sha: "d" * 40)
    end
    let(:read_client) { instance_double(GithubClient) }
    let(:hosted_target) do
      { key: ".github/workflows/ci.yml", version: "paid_rspec_full_v1:123:#{'a' * 40}", digest: "b" * 64 }
    end
    let(:hosted_attributes) do
      attributes.merge(stage: "merged_revision", phase: "release_deployment", target_shape: "source_pr_merged_revision",
        execution_path: "hosted_ci", target_key: ".github/workflows/ci.yml")
    end

    before do
      assessment_run = issue.agent_runs.completed.order(:id).last
      assessment = assessment_run.reconciliation.fetch("assessment")
      assessment["source_revision"] = PartialCloseouts::Assessment.source_revision_for(issue)
      assessment_run.update!(reconciliation: { "assessment" => assessment })
      allow(project).to receive(:client).and_return(read_client)
      allow(CloseoutVerifications::HostedCiContract).to receive(:resolve)
        .with(client: read_client, repository: project.full_name, workflow_path: ".github/workflows/ci.yml",
          source_sha: source_pr.last_scanned_head_sha)
        .and_return(hosted_target)
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-007
    it "pins server-derived workflow authority with an explicit hosted environment" do
      mapping = described_class.approve(project:, actor: maintainer, issue:, attributes: hosted_attributes)

      expect(mapping).to have_attributes(execution_path: "hosted_ci", stage: "merged_revision", environment_class: "github_actions",
        target_key: hosted_target.fetch(:key), target_version: hosted_target.fetch(:version), target_digest: hosted_target.fetch(:digest))
      expect(described_class.target_current?(mapping:, project:)).to be(true)
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-007
    it "keeps the reviewed workflow bound to the delivered source after main changes" do
      expect(read_client).not_to receive(:default_branch_head)

      mapping = described_class.approve(project:, actor: maintainer, issue:, attributes: hosted_attributes)
      expect(described_class.target_current?(mapping:, project:)).to be(true)
    end

    # @spec HOSTED-CI-EVIDENCE-007 HOSTED-CI-EVIDENCE-011
    it "rechecks a bounded internal target observation under a row lock without provider I/O" do
      mapping = described_class.approve(project:, actor: maintainer, issue:, attributes: hosted_attributes)
      observation = described_class.observe_target(mapping:, project:)
      expect(CloseoutVerifications::HostedCiContract).not_to receive(:resolve)

      mapping.with_lock do
        expect(described_class.target_current?(mapping:, project:, target_observation: observation)).to be(true)
      end
    end

    # @spec HOSTED-CI-EVIDENCE-007 HOSTED-CI-EVIDENCE-011
    it "rejects an expired observation without renewing it under the lock" do
      mapping = described_class.approve(project:, actor: maintainer, issue:, attributes: hosted_attributes)
      observation = described_class.observe_target(mapping:, project:)
      later = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 31
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(later)
      expect(CloseoutVerifications::HostedCiContract).not_to receive(:resolve)

      expect(described_class.target_current?(mapping:, project:, target_observation: observation)).to be(false)
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-011
    it "does not reuse an observation for a replacement reviewed mapping" do
      mapping = described_class.approve(project:, actor: maintainer, issue:, attributes: hosted_attributes)
      observation = described_class.observe_target(mapping:, project:)
      replacement = described_class.approve(project:, actor: maintainer, issue:, attributes: hosted_attributes)
      expect(CloseoutVerifications::HostedCiContract).not_to receive(:resolve)

      expect(described_class.target_current?(mapping: replacement, project:, target_observation: observation)).to be(false)
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-011
    it "rejects serialized metadata and missing observations without querying the provider" do
      mapping = described_class.approve(project:, actor: maintainer, issue:, attributes: hosted_attributes)
      expect(CloseoutVerifications::HostedCiContract).not_to receive(:resolve)

      [ hosted_target, nil ].each do |metadata|
        expect(described_class.target_current?(mapping:, project:, target_observation: metadata)).to be(false)
      end
    end

    # @spec HOSTED-CI-EVIDENCE-001
    it "rejects hosted mappings for a pre-merge execution stage" do
      expect { described_class.approve(project:, actor: maintainer, issue:, attributes: hosted_attributes.merge(
        stage: "pre_merge", phase: "coding", target_shape: "source_pr_head"
      )) }.to raise_error(StagedCloseoutAdoption::Error, /hosted.*merged.revision/i)
      expect(project.staged_closeout_mappings).to be_empty
    end

    # @spec HOSTED-CI-EVIDENCE-007
    it "invalidates the mapping when the current workflow or proof contract changes" do
      mapping = described_class.approve(project:, actor: maintainer, issue:, attributes: hosted_attributes)
      allow(CloseoutVerifications::HostedCiContract).to receive(:resolve).and_return(hosted_target.merge(digest: "c" * 64))

      expect(described_class.target_current?(mapping:, project:)).to be(false)
      expect(mapping.reload).to have_attributes(status: "approved", target_digest: "b" * 64)
    end

    # @spec HOSTED-CI-EVIDENCE-003
    it "preserves a permission failure as unavailable without replacing prior reviewed authority" do
      mapping = described_class.approve(project:, actor: maintainer, issue:, attributes: hosted_attributes)
      allow(CloseoutVerifications::HostedCiContract).to receive(:resolve).and_raise(GithubClient::AuthenticationError)

      expect { described_class.approve(project:, actor: maintainer, issue:, attributes: hosted_attributes) }
        .to raise_error(StagedCloseoutAdoption::Error, /hosted.*unavailable/i)
      expect(mapping.reload).to have_attributes(status: "approved", invalidated_at: nil)
      expect(project.staged_closeout_mappings.count).to eq(1)
    end

    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-011
    it "checks persisted intent under a claim lock without rebuilding provider evidence" do
      FeatureFlags.enable!(:automation_phases, project:)
      project.update!(automation_phase_settings: { "phases" => { "release_deployment" => true } })
      mapping = described_class.approve(project:, actor: maintainer, issue:, attributes: hosted_attributes)
      observation = described_class.observe_target(mapping:, project:)
      expect(PartialCloseouts::Assessment).not_to receive(:call)
      expect(CloseoutVerifications::HostedCiContract).not_to receive(:resolve)

      mapping.with_lock do
        result = described_class.eligible_for(mapping:, project:, issue:, observed_merge: true,
          target_observation: observation)
        expect(result).to be_eligible
      end
    end
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-018
  it "rejects a pre-merge mapping whose recipe does not run before commits" do
    recipe.update!(run_before_commit: false)

    expect { described_class.approve(project:, actor: maintainer, issue:, attributes:) }
      .to raise_error(StagedCloseoutAdoption::Error, /pre-merge.*before commits/)
    expect(project.staged_closeout_mappings).to be_empty
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-018
  it "retains acceptance-only recipes for reviewed merged-revision mappings" do
    recipe.update!(run_before_commit: false)
    mapping = described_class.approve(project:, actor: maintainer, issue:, attributes: attributes.merge(
      stage: "merged_revision", phase: "release_deployment", target_shape: "source_pr_merged_revision"
    ))

    expect(described_class.target_current?(mapping:, project:)).to be(true)
    expect(mapping).to have_attributes(target_key: recipe.id.to_s, stage: "merged_revision")
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-018
  it "invalidates a pre-merge recipe even when an opt-out preserves its timestamp" do
    mapping = described_class.approve(project:, actor: maintainer, issue:, attributes:)
    recipe.update_column(:run_before_commit, false)

    expect(described_class.target_current?(mapping:, project:)).to be(false)
  end

  it "preserves the legacy digest for the unchanged default native limit" do
    mapping = described_class.approve(project:, actor: maintainer, issue:, attributes:)

    expect(mapping.target_digest).to eq(Digest::SHA256.hexdigest([ recipe.id, recipe.command, recipe.check_type ].join("\0")))
  end

  # @spec PARTIAL-CLOSEOUT-059
  it "binds a reviewed limit even if a write preserves the target timestamp" do
    mapping = described_class.approve(project:, actor: maintainer, issue:, attributes:)
    recipe.update_column(:native_timeout_seconds, 600)

    expect(described_class.target_current?(mapping:, project:)).to be(false)
  end



  # @spec STAGED-CLOSEOUT-ADOPTION-002 STAGED-CLOSEOUT-ADOPTION-003
  it "pins an authorized reviewed recipe and preserves the superseded revision" do
    first = described_class.approve(project:, actor: maintainer, issue:, attributes:)
    second = described_class.approve(project:, actor: maintainer, issue:, attributes: attributes.merge(freshness_seconds: 7200))

    expect(first.reload).to have_attributes(status: "superseded", invalidation_reason: "replaced_by_review")
    expect(second).to have_attributes(status: "approved", revision: 2, reviewed_by: maintainer)
    expect(second.target_digest).to be_present
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-002
  it "attributes revocation and appends a new revision after reapproval" do
    mapping = described_class.approve(project:, actor: maintainer, issue:, attributes:)
    revoker = create(:user, :owner, account: project.account)

    described_class.revoke(mapping:, project:, actor: revoker, issue:, attributes: {})
    replacement = described_class.approve(project:, actor: maintainer, issue:, attributes:)

    expect(mapping.reload).to have_attributes(status: "revoked", invalidated_by: revoker, invalidated_at: be_present)
    expect(replacement).to have_attributes(status: "approved", revision: 2)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-002 STAGED-CLOSEOUT-ADOPTION-004
  it "leaves revoked and superseded mapping history unchanged when revoked again" do
    revoked = described_class.approve(project:, actor: maintainer, issue:, attributes:)
    described_class.revoke(mapping: revoked, project:, actor: maintainer, issue:, attributes: {})
    revoked_history = revoked.reload.attributes.slice("status", "invalidated_by_id", "invalidated_at", "invalidation_reason")

    superseded = described_class.approve(project:, actor: maintainer, issue:, attributes:)
    described_class.approve(project:, actor: maintainer, issue:, attributes: attributes.merge(freshness_seconds: 7200))
    superseded_history = superseded.reload.attributes.slice("status", "invalidated_by_id", "invalidated_at", "invalidation_reason")
    another_maintainer = create(:user, :owner, account: project.account)

    described_class.revoke(mapping: revoked, project:, actor: another_maintainer, issue:, attributes: {})
    described_class.revoke(mapping: superseded, project:, actor: another_maintainer, issue:, attributes: {})

    expect(revoked.reload).to have_attributes(revoked_history)
    expect(superseded.reload).to have_attributes(superseded_history)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-003
  it "rejects unknown criteria, mismatched stages, unavailable recipes, and an untrusted actor" do
    expect { described_class.approve(project:, actor: maintainer, issue:, attributes: attributes.merge(criterion_key: "Invented")) }
      .to raise_error(StagedCloseoutAdoption::Error, /criterion/)
    expect { described_class.approve(project:, actor: maintainer, issue:, attributes: attributes.merge(phase: "operations")) }
      .to raise_error(StagedCloseoutAdoption::Error, /stage/)
    expect { described_class.approve(project:, actor: maintainer, issue:, attributes: attributes.merge(target_key: -1)) }
      .to raise_error(StagedCloseoutAdoption::Error, /recipe/)
    expect { described_class.approve(project:, actor: create(:user, account: project.account), issue:, attributes:) }
      .to raise_error(StagedCloseoutAdoption::Error, /authorized/)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-003
  it "rejects a criterion from an assessment made before the issue intent changed" do
    issue.update!(body: "The reviewed acceptance intent changed.")

    expect { described_class.approve(project:, actor: maintainer, issue:, attributes:) }
      .to raise_error(StagedCloseoutAdoption::Error, /assessment is stale/)
    expect(project.staged_closeout_mappings).to be_empty
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-003
  it "rejects incomplete mapping attributes with a domain validation error" do
    %i[criterion_key stage phase target_shape execution_path target_key freshness_seconds].each do |key|
      expect { described_class.approve(project:, actor: maintainer, issue:, attributes: attributes.except(key)) }
        .to raise_error(StagedCloseoutAdoption::Error, /missing required mapping attributes: #{key}/)
    end
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-003
  it "rejects reviewer-scoped recipes that eligibility cannot resolve without an actor" do
    reviewer_recipe = create(:pre_commit_requirement, user: maintainer, account: project.account, enabled: true)

    expect { described_class.approve(project:, actor: maintainer, issue:, attributes: attributes.merge(target_key: reviewer_recipe.id)) }
      .to raise_error(StagedCloseoutAdoption::Error, /recipe is unavailable or unauthorized/)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-003
  it "does not permit a reviewer or issue from another tenant" do
    other_project = create(:project)
    other_owner = create(:user, :owner, account: other_project.account)

    expect { described_class.approve(project:, actor: other_owner, issue:, attributes:) }
      .to raise_error(StagedCloseoutAdoption::Error, /authorized/)
    expect { described_class.approve(project:, actor: maintainer, issue: create(:issue, project: other_project), attributes:) }
      .to raise_error(StagedCloseoutAdoption::Error, /project/)
  end
end
