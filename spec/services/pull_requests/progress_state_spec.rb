# frozen_string_literal: true

require "rails_helper"

RSpec.describe PullRequests::ProgressState, :no_db do
  before do
    stub_const("ProgressStateProjectStub", Class.new)
    stub_const("ProgressStateIssueStub", Struct.new(
      :id,
      :github_number,
      :review_goal_retry_reset_at,
      :operational_failure_reset_at,
      keyword_init: true
    ))
    stub_const("ProgressStateFakeRunScope", Class.new do
      attr_reader :offsets_fetched, :order_args, :where_calls

      def initialize(batches)
        @batches = batches
        @offsets_fetched = []
        @where_calls = []
        @offset_value = 0
      end

      def where(*args)
        where_calls << args
        self
      end

      def finished
        self
      end

      def not(*)
        self
      end

      def order(*args)
        @order_args = args
        self
      end

      def limit(value)
        @limit_value = value
        self
      end

      def offset(value)
        @offset_value = value
        self
      end

      def to_a
        offsets_fetched << @offset_value
        @batches.fetch(@offset_value, [])
      end
    end)
  end

  let(:run_class) do
    Struct.new(
      :id,
      :goal,
      :status,
      :trigger_type,
      :created_at,
      :started_at,
      :updated_at,
      :completed_at,
      :review_posted_at,
      :base_commit_sha,
      :expected_remote_head_sha,
      :result_commit_sha,
      :operational_failure_flag,
      :provider_unavailable_flag,
      :external_metadata,
      :review_execution_diagnostics,
      keyword_init: true
    ) do
      def finished?
        true
      end

      def operational_failure?
        operational_failure_flag
      end

      def provider_unavailable?
        provider_unavailable_flag
      end
    end
  end

  let(:project) { instance_double(ProgressStateProjectStub) }
  let(:issue) { issue_double }

  def build_run(goal:, status:, at:, review_posted_at: nil, operational_failure: false,
    provider_unavailable: false,
    base_commit_sha: nil, expected_remote_head_sha: nil, result_commit_sha: nil,
    external_metadata: nil, started_at: nil, trigger_type: "automatic", id: 99,
    review_execution_diagnostics: {})
    run_class.new(
      id: id,
      goal: goal,
      status: status,
      trigger_type: trigger_type,
      created_at: at,
      started_at: started_at,
      updated_at: at,
      completed_at: at,
      review_posted_at: review_posted_at,
      base_commit_sha: base_commit_sha,
      expected_remote_head_sha: expected_remote_head_sha,
      result_commit_sha: result_commit_sha,
      operational_failure_flag: operational_failure,
      provider_unavailable_flag: provider_unavailable,
      external_metadata: external_metadata,
      review_execution_diagnostics: review_execution_diagnostics
    )
  end

  def issue_double(review_goal_retry_reset_at: nil, operational_failure_reset_at: nil)
    instance_double(
      ProgressStateIssueStub,
      id: 7,
      github_number: 42,
      review_goal_retry_reset_at: review_goal_retry_reset_at,
      operational_failure_reset_at: operational_failure_reset_at
    )
  end

  def fake_run_scope(batches)
    ProgressStateFakeRunScope.new(batches)
  end

  def batched_history(now)
    {
      0 => [
        build_run(goal: "review", status: "failed", at: now),
        build_run(goal: "create_pr", status: "failed", at: now - 5.minutes)
      ],
      2 => [
        build_run(goal: "create_pr", status: "completed", at: now - 10.minutes),
        build_run(goal: "create_pr", status: "failed", at: now - 15.minutes)
      ],
      4 => [
        build_run(goal: "create_pr", status: "failed", at: now - 20.minutes)
      ]
    }
  end

  it "keeps one failure streak across failed draft and ready phase runs" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now),
      build_run(goal: "create_pr", status: "no_output", at: now - 5.minutes),
      build_run(goal: "create_pr", status: "failed", at: now - 10.minutes)
    ]

    result = described_class.call(project: project, issue: issue, runs: runs)

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(3)
    expect(result.latest_unsuccessful_run_goal).to eq("review")
  end

  it "resets the unified streak after successful create_pr progress" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now),
      build_run(goal: "create_pr", status: "completed", at: now - 5.minutes),
      build_run(goal: "create_pr", status: "failed", at: now - 10.minutes)
    ]

    result = described_class.call(project: project, issue: issue, runs: runs)

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(1)
    expect(result.last_meaningful_progress_at).to eq(now - 5.minutes)
  end

  it "does not reset the streak for a completed create_pr whose head is unresolved (#3271)" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    head_sha = "abc123"
    runs = [
      build_run(goal: "create_pr", status: "completed", at: now, result_commit_sha: head_sha)
    ]

    result = described_class.call(
      project: project,
      issue: issue,
      runs: runs,
      current_head_sha: head_sha,
      current_head_updated_at: now,
      current_head_resolved: false
    )

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(1)
    expect(result.last_meaningful_progress_at).to be_nil
  end

  it "resets the streak for a completed create_pr whose head is resolved" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    head_sha = "abc123"
    runs = [
      build_run(goal: "create_pr", status: "failed", at: now),
      build_run(goal: "create_pr", status: "completed", at: now - 5.minutes, result_commit_sha: head_sha)
    ]

    result = described_class.call(
      project: project,
      issue: issue,
      runs: runs,
      current_head_sha: head_sha,
      current_head_updated_at: now - 5.minutes,
      current_head_resolved: true
    )

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(1)
    expect(result.last_meaningful_progress_at).to eq(now - 5.minutes)
  end

  it "resets the streak for a completed create_pr when head resolution is unknown" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    head_sha = "abc123"
    runs = [
      build_run(goal: "create_pr", status: "failed", at: now),
      build_run(goal: "create_pr", status: "completed", at: now - 5.minutes, result_commit_sha: head_sha)
    ]

    result = described_class.call(
      project: project,
      issue: issue,
      runs: runs,
      current_head_sha: head_sha,
      current_head_updated_at: now - 5.minutes
    )

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(1)
    expect(result.last_meaningful_progress_at).to eq(now - 5.minutes)
  end

  it "does not penalize a completed create_pr that did not push the unresolved head" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "create_pr", status: "completed", at: now - 5.minutes, result_commit_sha: "old-head")
    ]

    result = described_class.call(
      project: project,
      issue: issue,
      runs: runs,
      current_head_sha: "new-head",
      current_head_updated_at: now,
      current_head_resolved: false
    )

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(0)
    expect(result.last_meaningful_progress_at).to eq(now)
  end

  it "resets the unified streak after a review is posted" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "create_pr", status: "failed", at: now),
      build_run(goal: "review", status: "failed", at: now - 5.minutes, review_posted_at: now - 5.minutes),
      build_run(goal: "create_pr", status: "failed", at: now - 10.minutes)
    ]

    result = described_class.call(project: project, issue: issue, runs: runs)

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(1)
    expect(result.last_meaningful_progress_at).to eq(now - 5.minutes)
  end

  it "resets the unified streak after a completed clean review" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now),
      build_run(goal: "review", status: "completed", at: now - 5.minutes),
      build_run(goal: "create_pr", status: "failed", at: now - 10.minutes)
    ]

    result = described_class.call(project: project, issue: issue, runs: runs)

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(1)
    expect(result.last_meaningful_progress_at).to eq(now - 5.minutes)
  end

  it "preserves ordinary review progress when exact-head provenance is not required" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [ build_run(goal: "review", status: "completed", at: now - 5.minutes) ]

    result = described_class.call(
      project: project,
      issue: issue,
      runs: runs,
      current_head_sha: "current-head"
    )

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(0)
    expect(result.last_meaningful_progress_at).to eq(now - 5.minutes)
  end

  # @spec PR-ESCALATION-032
  it "does not treat a review for an old head as recovery for the current head" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "completed", at: now - 5.minutes, expected_remote_head_sha: "old-head"),
      build_run(goal: "create_pr", status: "failed", at: now - 10.minutes)
    ]

    result = described_class.call(
      project: project,
      issue: issue,
      runs: runs,
      current_head_sha: "current-head",
      current_head_updated_at: now - 15.minutes,
      require_current_head_review: true
    )

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(2)
    expect(result.last_meaningful_progress_at).to be_nil
  end

  # @spec PR-ESCALATION-032
  it "does not substitute a completed create_pr for required current-head review provenance" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "create_pr", status: "completed", at: now - 5.minutes,
        result_commit_sha: "current-head")
    ]

    result = described_class.call(
      project: project,
      issue: issue,
      runs: runs,
      current_head_sha: "current-head",
      current_head_updated_at: now - 15.minutes,
      require_current_head_review: true
    )

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(1)
    expect(result.last_meaningful_progress_at).to be_nil
  end

  # @spec PR-ESCALATION-032
  it "returns the review run that established current-head recovery" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "completed", at: now - 5.minutes,
        base_commit_sha: "merge-base", expected_remote_head_sha: "current-head"),
      build_run(goal: "create_pr", status: "failed", at: now - 10.minutes)
    ]

    result = described_class.call(
      project: project,
      issue: issue,
      runs: runs,
      current_head_sha: "current-head",
      current_head_updated_at: now - 15.minutes,
      require_current_head_review: true
    )

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(0)
    expect(result.last_meaningful_progress_at).to eq(now - 5.minutes)
    expect(result.last_meaningful_progress_run_id).to eq(99)
    expect(result.last_meaningful_progress_run_completed_at).to eq(now - 5.minutes)
  end

  it "uses persisted pre-run head provenance for older review runs" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "completed", at: now - 5.minutes,
        external_metadata: { "pre_run_head_sha" => "current-head" }),
      build_run(goal: "create_pr", status: "failed", at: now - 10.minutes)
    ]

    result = described_class.call(
      project: project,
      issue: issue,
      runs: runs,
      current_head_sha: "current-head",
      current_head_updated_at: now - 15.minutes,
      require_current_head_review: true
    )

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(0)
  end

  it "resets the unified streak after a successful manual review run" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now),
      build_run(goal: "review", status: "completed", at: now - 5.minutes, trigger_type: "manual"),
      build_run(goal: "create_pr", status: "failed", at: now - 10.minutes)
    ]

    result = described_class.call(project: project, issue: issue, runs: runs)

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(1)
    expect(result.last_meaningful_progress_at).to eq(now - 5.minutes)
  end

  it "resets the unified streak when the PR head has moved to a new commit" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now - 2.minutes, result_commit_sha: "old-head"),
      build_run(goal: "create_pr", status: "failed", at: now - 7.minutes, result_commit_sha: "old-head")
    ]

    result = described_class.call(
      project: project,
      issue: issue,
      runs: runs,
      current_head_sha: "new-head",
      current_head_updated_at: now
    )

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(0)
    expect(result.last_meaningful_progress_at).to eq(now)
  end

  it "resets the streak for failed runs without result_commit_sha when the PR head moved after them" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now - 2.minutes),
      build_run(goal: "create_pr", status: "failed", at: now - 7.minutes)
    ]

    result = described_class.call(
      project: project,
      issue: issue,
      runs: runs,
      current_head_sha: "new-head",
      current_head_updated_at: now
    )

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(0)
    expect(result.last_meaningful_progress_at).to eq(now)
  end

  it "does not reset the streak for failed runs without result_commit_sha when head update time is unknown" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now - 2.minutes),
      build_run(goal: "create_pr", status: "failed", at: now - 7.minutes)
    ]

    result = described_class.call(
      project: project,
      issue: issue,
      runs: runs,
      current_head_sha: "new-head",
      current_head_updated_at: nil
    )

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(2)
  end

  it "resets the streak from explicit human progress markers" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    reset_issue = issue_double(review_goal_retry_reset_at: now - 2.minutes)
    runs = [
      build_run(goal: "review", status: "failed", at: now - 5.minutes),
      build_run(goal: "create_pr", status: "failed", at: now - 10.minutes)
    ]

    result = described_class.call(project: project, issue: reset_issue, runs: runs)

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(0)
    expect(result.last_meaningful_progress_at).to eq(now - 2.minutes)
  end

  it "ignores runs that started before an explicit reset even if they finished after it" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    reset_issue = issue_double(review_goal_retry_reset_at: now - 1.hour)
    runs = [
      build_run(goal: "review", status: "failed", at: now - 10.minutes),
      build_run(
        goal: "review",
        status: "completed",
        at: now - 30.minutes,
        started_at: now - 2.hours
      )
    ]

    result = described_class.call(project: project, issue: reset_issue, runs: runs)

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(1)
    expect(result.last_meaningful_progress_at).to eq(now - 1.hour)
  end

  it "continues past late-finishing pre-reset runs to count newer current-cycle failures" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    reset_at = now - 10.minutes
    reset_issue = issue_double(review_goal_retry_reset_at: reset_at)
    runs = [
      build_run(goal: "create_pr", status: "failed", at: now - 1.minute, started_at: now - 30.minutes),
      build_run(goal: "review", status: "failed", at: now - 2.minutes, started_at: now - 3.minutes),
      build_run(goal: "create_pr", status: "failed", at: now - 4.minutes, started_at: now - 5.minutes)
    ]

    result = described_class.call(project: project, issue: reset_issue, runs: runs)

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(2)
    expect(result.latest_unsuccessful_run_goal).to eq("review")
    expect(result.last_meaningful_progress_at).to eq(reset_at)
  end

  it "does not let phase transitions alone change the counting regime" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now),
      build_run(goal: "create_pr", status: "failed", at: now - 5.minutes)
    ]
    draft_result = described_class.call(project: project, issue: issue_double, runs: runs)
    ready_result = described_class.call(project: project, issue: issue_double, runs: runs)

    expect(draft_result.consecutive_unsuccessful_automatic_runs).to eq(2)
    expect(ready_result.consecutive_unsuccessful_automatic_runs).to eq(2)
  end

  it "tracks consecutive operational failures across create_pr and review runs" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now, operational_failure: true),
      build_run(goal: "create_pr", status: "timeout", at: now - 5.minutes, operational_failure: true),
      build_run(goal: "create_pr", status: "failed", at: now - 10.minutes, operational_failure: false)
    ]

    result = described_class.call(project: project, issue: issue, runs: runs)

    expect(result.consecutive_operational_failures).to eq(2)
    expect(result.consecutive_unsuccessful_automatic_runs).to eq(3)
  end

  it "stops the automatic failure streak at an intervening failed manual PR run" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now),
      build_run(goal: "review", status: "failed", at: now - 5.minutes, trigger_type: "manual"),
      build_run(goal: "create_pr", status: "failed", at: now - 10.minutes)
    ]

    result = described_class.call(project: project, issue: issue, runs: runs)

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(1)
    expect(result.consecutive_operational_failures).to eq(0)
  end

  it "does not report a pre-boundary automatic run as the latest automatic run" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now, trigger_type: "manual"),
      build_run(goal: "create_pr", status: "failed", at: now - 5.minutes)
    ]

    result = described_class.call(project: project, issue: issue, runs: runs)

    expect(result.latest_automatic_run_at).to be_nil
    expect(result.latest_unsuccessful_run_at).to be_nil
  end

  it "stops the operational failure streak at an intervening failed manual PR run" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now, operational_failure: true),
      build_run(goal: "create_pr", status: "failed", at: now - 5.minutes, trigger_type: "manual"),
      build_run(goal: "create_pr", status: "timeout", at: now - 10.minutes, operational_failure: true)
    ]

    result = described_class.call(project: project, issue: issue, runs: runs)

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(1)
    expect(result.consecutive_operational_failures).to eq(1)
  end

  it "tracks provider-transient outages within the operational failure streak" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "create_pr", status: "rate_limited", at: now,
        operational_failure: true, provider_unavailable: true),
      build_run(goal: "create_pr", status: "rate_limited", at: now - 5.minutes,
        operational_failure: true, provider_unavailable: true),
      build_run(goal: "create_pr", status: "rate_limited", at: now - 10.minutes,
        operational_failure: true, provider_unavailable: true)
    ]

    result = described_class.call(project: project, issue: issue, runs: runs)

    expect(result.consecutive_operational_failures).to eq(3)
    expect(result.consecutive_provider_transient_outages).to eq(3)
    expect(result.all_provider_transient_outages?).to be true
  end

  it "does not flag all_provider_transient_outages? when streak has a non-transient operational failure" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "create_pr", status: "rate_limited", at: now,
        operational_failure: true, provider_unavailable: true),
      build_run(goal: "create_pr", status: "timeout", at: now - 5.minutes,
        operational_failure: true, provider_unavailable: false),
      build_run(goal: "create_pr", status: "rate_limited", at: now - 10.minutes,
        operational_failure: true, provider_unavailable: true)
    ]

    result = described_class.call(project: project, issue: issue, runs: runs)

    expect(result.consecutive_operational_failures).to eq(3)
    expect(result.consecutive_provider_transient_outages).to eq(2)
    expect(result.all_provider_transient_outages?).to be false
  end

  it "reports zero consecutive_provider_transient_outages when no operational failures exist" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "create_pr", status: "failed", at: now, operational_failure: false)
    ]

    result = described_class.call(project: project, issue: issue, runs: runs)

    expect(result.consecutive_operational_failures).to eq(0)
    expect(result.consecutive_provider_transient_outages).to eq(0)
    expect(result.all_provider_transient_outages?).to be false
  end

  it "stuck? is gated on scan confirmations, not wall-clock time" do
    now = Time.zone.parse("2026-05-15 12:00:00")
    runs = [
      build_run(goal: "review", status: "failed", at: now - 10.minutes),
      build_run(goal: "review", status: "failed", at: now - 20.minutes),
      build_run(goal: "review", status: "failed", at: now - 30.minutes)
    ]

    travel_to(now) do
      result = described_class.call(project: project, issue: issue, runs: runs)

      # With 3 failures and no progress, the streak is at the limit. But stuck?
      # is NOT true until the scan-confirmation count reaches the threshold —
      # elapsed wall-clock time is irrelevant (downtime must not cause this).
      expect(result.last_meaningful_progress_at).to be_nil
      expect(result.stuck?(limit: 3, confirmations: 0, required_confirmations: 2)).to be false
      expect(result.stuck?(limit: 3, confirmations: 1, required_confirmations: 2)).to be false
      expect(result.stuck?(limit: 3, confirmations: 2, required_confirmations: 2)).to be true
    end
  end

  it "stuck? returns false when there are no unsuccessful runs at all" do
    result = described_class.call(project: project, issue: issue, runs: [])

    expect(result.stuck?(limit: 1, confirmations: 99, required_confirmations: 1)).to be false
  end

  it "loads database-backed history in ordered batches and stops after meaningful progress" do
    stub_const("#{described_class}::RUN_BATCH_SIZE", 2)

    now = Time.zone.parse("2026-05-15 12:00:00")
    scope = fake_run_scope(batched_history(now))
    allow(project).to receive(:agent_runs).and_return(scope)

    result = described_class.call(project: project, issue: issue)

    expect(result.consecutive_unsuccessful_automatic_runs).to eq(2)
    expect(result.last_meaningful_progress_at).to eq(now - 10.minutes)
    expect(scope.offsets_fetched).to eq([ 0, 2 ])
    expect(scope.order_args).to be_present
  end

  it "loads runs linked directly to the PR issue as well as by PR number" do
    scope = fake_run_scope({})
    allow(AgentRun).to receive(:pr_history_scope).with(
      project: project,
      issue: issue,
      pr_number: 42
    ).and_return(scope)

    described_class.call(project: project, issue: issue)

    expect(AgentRun).to have_received(:pr_history_scope).with(
      project: project,
      issue: issue,
      pr_number: 42
    )
    expect(scope.where_calls).to include([ goal: described_class::GOALS ])
  end
end
