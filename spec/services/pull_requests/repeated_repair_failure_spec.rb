# frozen_string_literal: true

require "rails_helper"

RSpec.describe PullRequests::RepeatedRepairFailure do
  let(:issue) { create(:issue, :pull_request) }

  def failed_repair(head: "first", focus: "review_feedback", error: "Post-run dependency lockfile validation failed: Unable to inspect dependency lockfiles")
    create(:agent_run, project: issue.project, issue:, source_pull_request_number: issue.github_number,
      trigger_type: "automatic", goal: "create_pr", focus:, expected_remote_head_sha: head,
      status: "failed", error_message: error, completed_at: Time.current)
  end

  # @spec AUTO-MERGE-021
  it "parks matching failures without blocking another revision or focus" do
    2.times { failed_repair }

    expect(described_class.call(issue:, head_sha: "first", focus: "review_feedback")[:reason]).to eq("lockfile_inspection")
    expect(described_class.call(issue:, head_sha: "second", focus: "review_feedback")).to be_nil
    expect(described_class.call(issue:, head_sha: "first", focus: "ci_fix")).to be_nil
  end

  it "attributes pre-checkout infrastructure failures to the admitted head" do
    2.times do
      run = failed_repair(head: nil, error: "Clone failed: /workspace/.git: No space left on device")
      run.update!(external_metadata: { "admitted_pr_head" => "first" })
    end

    expect(described_class.call(issue:, head_sha: "first", focus: "review_feedback")[:reason]).to eq("workspace_disk_full")
  end

  it "requires a successful manual attempt to release a parked focus" do
    2.times { failed_repair }
    manual = failed_repair
    manual.update!(trigger_type: "manual")

    expect(described_class.call(issue:, head_sha: "first", focus: "review_feedback")).to be_present

    manual.update!(status: "completed")
    expect(described_class.call(issue:, head_sha: "first", focus: "review_feedback")).to be_nil
  end

  it "does not park across an explicit reset" do
    failed_repair
    issue.update!(operational_failure_reset_at: Time.current)
    failed_repair

    expect(described_class.call(issue:, head_sha: "first", focus: "review_feedback")).to be_nil
  end

  # @spec AUTO-MERGE-025
  context "with CI repairs producing no Git changes" do
    let(:actor) { create(:user, :owner) }
    let(:issue) { create(:issue, :pull_request, project: create(:project, account: actor.account, created_by: actor)) }
    let(:head) { "a" * 40 }
    let(:checks) { [ { name: "RSpec", app_slug: "github-actions", conclusion: "failure", output_text: "expected true, got false", id: 1 } ] }
    let(:evidence) { Ci::RepairEvidence.call(checks) }

    def no_change_repair(evidence: self.evidence, head: self.head)
      create(:agent_run, project: issue.project, issue:, source_pull_request_number: issue.github_number,
        trigger_type: "automatic", goal: "create_pr", focus: "ci_fix", expected_remote_head_sha: head,
        status: "no_output", error_message: "no_changes", completed_at: Time.current,
        external_metadata: { "ci_repair_evidence" => evidence })
    end

    def park(evidence: self.evidence, head: self.head)
      described_class.call(issue:, head_sha: head, focus: "ci_fix", ci_evidence: evidence)
    end

    it "bounds two repairs, ignores intervening reviews, and records an actionable technical stop" do
      source = create(:issue, project: issue.project)
      issue.update!(parent_issue: source)
      first = no_change_repair
      create(:agent_run, project: issue.project, issue:, source_pull_request_number: issue.github_number,
        goal: "review", status: "completed", completed_at: Time.current)
      expect(park).to be_nil
      second = no_change_repair

      expect(park).to include(reason: "ci_no_changes", head_sha: head, run_ids: [ second.id, first.id ], failed_checks: evidence)
      blocker = PullRequests::TechnicalMergeBlockers.entries(issue).sole
      expect(blocker).to include("head_sha" => head, "owner_issue_id" => source.id)
      expect(blocker["reason"]).to include("RSpec", first.id.to_s, second.id.to_s)
      expect(PullRequests::TechnicalMergeBlockers.blocked?(issue)).to be(true)
      expect(park).to be_present
      expect(PullRequests::TechnicalMergeBlockers.entries(issue).sole["version"]).to eq(blocker["version"])
    end

    it "keeps an unlinked PR parked with an actionable source-issue diagnostic" do
      2.times { no_change_repair }
      expect(park[:release_condition]).to include("Link a source issue")
      expect(PullRequests::TechnicalMergeBlockers.entries(issue)).to be_empty
    end

    it "does not renew for new check IDs, run attempts, duplicate checks, or missing evidence" do
      2.times { no_change_repair }
      rerun = checks.first.merge(id: 99, workflow_run_id: 100, run_attempt: 2, completed_at: Time.current)
      expect(park(evidence: Ci::RepairEvidence.call([ rerun, rerun ]))).to be_present
      expect(park(evidence: nil)).to be_present
      expect(park(evidence: Ci::RepairEvidence.call([ rerun.merge(output_text: "") ]))).to be_present
    end

    it "renews for a new head or materially different failed checks" do
      2.times { no_change_repair }
      expect(park(head: "b" * 40)).to be_nil
      %i[name conclusion output_text app_slug].each do |field|
        expect(park(evidence: Ci::RepairEvidence.call([ checks.first.merge(field => "different") ]))).to be_nil
      end
    end

    it "does not renew an exhausted failure when another scan reports older evidence" do
      2.times { no_change_repair }
      changed = Ci::RepairEvidence.call([ checks.first.merge(name: "Lint") ])
      2.times { no_change_repair(evidence: changed) }
      expect(park(evidence: evidence)).to be_present
      expect(park(evidence: changed)).to be_present
    end

    it "retains explicit operator reset and successful manual repair recovery" do
      2.times { no_change_repair }
      issue.update!(operational_failure_reset_at: Time.current)
      expect(park).to be_nil
      2.times { no_change_repair }
      expect(park).to be_present
      create(:agent_run, project: issue.project, issue:, source_pull_request_number: issue.github_number,
        trigger_type: "manual", goal: "create_pr", focus: "ci_fix", status: "completed", completed_at: Time.current)
      expect(park).to be_nil
    end

    it "does not count unrelated or changed-output repairs" do
      no_change_repair
      failed_repair(focus: "review_feedback")
      expect(park).to be_nil
      run = no_change_repair
      run.update!(status: "completed", result_commit_sha: "b" * 40)
      expect(park).to be_nil
    end
  end

  # @spec AUTO-MERGE-026
  context "with a recorded ci_environment_unavailable technical blocker" do
    let(:actor) { create(:user, :owner) }
    let(:source) { create(:issue, project: issue.project) }
    let(:issue) { create(:issue, :pull_request, project: create(:project, account: actor.account, created_by: actor)) }
    let(:head) { "a" * 40 }

    before { issue.update!(parent_issue: source) }

    def record_environment_blocker(head: self.head)
      PullRequests::TechnicalMergeBlockers.record!(issue:, actor:, key: described_class::ENVIRONMENT_UNAVAILABLE_KEY,
        head_sha: head, reason: "Missing native bridge in the execution image; not a repository defect.",
        owner_issue_id: source.id, release_condition: "Rerun the same check after the image is rebuilt.")
    end

    it "reuses the existing blocker instead of admitting another repair on the same head" do
      record_environment_blocker

      park = described_class.call(issue:, head_sha: head, focus: "ci_fix")

      expect(park).to include(reason: described_class::ENVIRONMENT_UNAVAILABLE_KEY, head_sha: head,
        release_condition: "Rerun the same check after the image is rebuilt.")
      expect(PullRequests::TechnicalMergeBlockers.entries(issue).sole["key"]).to eq(described_class::ENVIRONMENT_UNAVAILABLE_KEY)
    end

    it "parks on a single occurrence without requiring a repeated attempt" do
      record_environment_blocker

      expect(AgentRun.where(issue:).count).to eq(0)
      expect(described_class.call(issue:, head_sha: head, focus: "ci_fix")).to be_present
    end

    it "permits reassessment on a new head" do
      record_environment_blocker

      expect(described_class.call(issue:, head_sha: "b" * 40, focus: "ci_fix")).to be_nil
    end

    it "does not apply to other focuses" do
      record_environment_blocker

      expect(described_class.call(issue:, head_sha: head, focus: "review_feedback")).to be_nil
    end

    it "stops parking once the blocker is resolved" do
      entry = record_environment_blocker
      PullRequests::TechnicalMergeBlockers.resolve_observed!(issue:, actor:, key: described_class::ENVIRONMENT_UNAVAILABLE_KEY,
        version: entry["version"], head_sha: head, evidence: "Image rebuilt; the same check now passes.")

      expect(described_class.call(issue:, head_sha: head, focus: "ci_fix")).to be_nil
    end
  end
end
