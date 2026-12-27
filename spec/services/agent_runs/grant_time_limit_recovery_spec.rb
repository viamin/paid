# frozen_string_literal: true

require "rails_helper"
require "timeout"

# @spec TIME-LIMIT-RECOVERY-001 TIME-LIMIT-RECOVERY-002 TIME-LIMIT-RECOVERY-003 TIME-LIMIT-RECOVERY-004
# @spec TIME-LIMIT-RECOVERY-005 TIME-LIMIT-RECOVERY-006
RSpec.describe AgentRuns::GrantTimeLimitRecovery do
  self.use_transactional_tests = false

  let(:account) { create(:account) }
  let(:owner) { create(:user, account:) } # first user for a fresh account auto-absorbs the owner role
  let(:project) { create(:project, account:, created_by: owner, auto_pick_enabled: false) }
  let(:issue) { create(:issue, project:, paid_state: "failed", github_state: "open") }

  after { account.destroy! if account.persisted? }

  def create_time_limit_stop(**attrs)
    create(:agent_run, :timeout, project:, issue:, goal: "create_pr", trigger_type: "manual",
      guardrail_violation_type: "time_limit", **attrs)
  end

  describe "verified absence of recoverable work" do
    it "grants one fresh attempt and marks the original retried" do
      run = create_time_limit_stop

      result = described_class.call(issue:, agent_run: run, actor: owner)

      expect(result).to be_granted
      expect(result.grant).to have_attributes(status: "granted", reason: nil, agent_run_id: run.id)
      successor = result.grant.successor_agent_run
      expect(successor).to have_attributes(status: "queued", project_id: project.id, issue_id: issue.id)
      expect(run.reload.status).to eq("retried")
      expect(result.grant.evidence).to include("existing_active_run" => false, "cost_budget_allowed" => true)
    end

    it "carries lineage metadata and run configuration onto the successor" do
      run = create_time_limit_stop(custom_prompt: "Fix the bug", priority_tier: "P1")

      result = described_class.call(issue:, agent_run: run, actor: owner)

      successor = result.grant.successor_agent_run
      expect(successor.goal).to eq("create_pr")
      expect(successor.custom_prompt).to eq("Fix the bug")
      expect(successor.priority_tier).to eq("P1")
      expect(successor.external_metadata["time_limit_recovery_authorization"]).to be(true)
      expect(successor.external_metadata[AgentRun::MANUAL_RETRY_PARENT_METADATA_KEY]).to eq(run.id)
    end
  end

  describe "saved work" do
    it "refuses a run that already pushed a commit, without creating a successor" do
      run = create_time_limit_stop(result_commit_sha: "a" * 40)

      result = described_class.call(issue:, agent_run: run, actor: owner)

      expect(result).to be_refused
      expect(result.reason).to eq(:recoverable_work_present)
      expect(result.grant.successor_agent_run).to be_nil
      expect(AgentRun.where(project:, issue:).count).to eq(1)
      expect(run.reload.status).not_to eq("retried")
    end

    it "refuses a run that already opened a pull request" do
      run = create_time_limit_stop(pull_request_number: 42)

      result = described_class.call(issue:, agent_run: run, actor: owner)

      expect(result.reason).to eq(:recoverable_work_present)
    end
  end

  describe "unknown inventory" do
    it "refuses while the failed workspace is retained and not yet confirmed empty" do
      started_at = 2.hours.ago
      run = create_time_limit_stop(
        started_at:, container_retained_until: 1.hour.from_now,
        external_metadata: { "failed_workspace_retention" => { "execution_started_at" => started_at.utc.iso8601(6) } }
      )

      result = described_class.call(issue:, agent_run: run, actor: owner)

      expect(result.reason).to eq(:inventory_unavailable)
      expect(result.grant.successor_agent_run).to be_nil
    end
  end

  describe "revoked authority" do
    it "refuses an actor without the account owner role" do
      run = create_time_limit_stop
      owner # absorb the owner role on this account first
      member = create(:user, :member, account:)

      result = described_class.call(issue:, agent_run: run, actor: member)

      expect(result).to be_refused
      expect(result.reason).to eq(:not_authorized)
    end

    it "refuses without persisting a grant when no actor is present" do
      run = create_time_limit_stop

      result = described_class.call(issue:, agent_run: run, actor: nil)

      expect(result).to be_refused
      expect(result.reason).to eq(:not_authorized)
      expect(result.grant).to be_nil
      expect(TimeLimitRecoveryGrant.where(issue:)).to be_none
    end
  end

  describe "concurrency" do
    it "grants exactly one allowance across concurrent requests for the same issue" do
      run = create_time_limit_stop
      outcomes = concurrent_recovery_results(run)

      expect(outcomes.count(&:granted?)).to eq(1)
      expect(outcomes.count(&:refused?)).to eq(1)
      expect(AgentRun.where(project:, issue:).where.not(id: run.id).count).to eq(1)
      expect(TimeLimitRecoveryGrant.granted.where(issue:).count).to eq(1)
    end
  end

  describe "repeated timeouts" do
    it "does not create a second allowance when the granted successor also times out" do
      run = create_time_limit_stop
      first = described_class.call(issue:, agent_run: run, actor: owner)
      expect(first).to be_granted

      successor = first.grant.successor_agent_run
      successor.update!(status: "timeout", guardrail_violation_type: "time_limit", completed_at: Time.current)

      second = described_class.call(issue:, agent_run: successor, actor: owner)

      expect(second).to be_refused
      expect(second.reason).to eq(:allowance_exhausted)
      expect(AgentRun.where(project:, issue:).count).to eq(2)
    end

    it "refuses when a later create_pr run completed after the time-limit stop" do
      run = create_time_limit_stop
      create(:agent_run, :completed, project:, issue:, goal: "create_pr", trigger_type: "manual")

      result = described_class.call(issue:, agent_run: run, actor: owner)

      expect(result).to be_refused
      expect(result.reason).to eq(:no_time_limit_stop)
      expect(AgentRun.where(project:, issue:).count).to eq(2)
    end
  end

  describe "other blocking reasons" do
    it "refuses when another run already owns the issue" do
      run = create_time_limit_stop
      create(:agent_run, project:, issue:, status: "running", goal: "analyze_issue")

      result = described_class.call(issue:, agent_run: run, actor: owner)

      expect(result.reason).to eq(:existing_active_run)
    end

    it "refuses an explicit project pause" do
      run = create_time_limit_stop
      project.update!(paused: true)

      result = described_class.call(issue:, agent_run: run, actor: owner)

      expect(result.reason).to eq(:explicit_stop)
    end

    it "refuses an explicit issue pause" do
      run = create_time_limit_stop
      issue.update_columns(paused: true)

      result = described_class.call(issue:, agent_run: run, actor: owner)

      expect(result.reason).to eq(:explicit_stop)
    end

    it "refuses an exhausted cost budget" do
      run = create_time_limit_stop
      create(:cost_budget, :hard_stop, project:, current_usage_cents: 100_000)

      result = described_class.call(issue:, agent_run: run, actor: owner)

      expect(result.reason).to eq(:cost_budget_exhausted)
    end

    it "refuses when the issue has no time-limit stop" do
      result = described_class.call(issue:, agent_run: nil, actor: owner)

      expect(result).to be_refused
      expect(result.reason).to eq(:no_time_limit_stop)
      expect(result.grant.agent_run_id).to be_nil
    end
  end

  private

  def concurrent_recovery_results(run)
    ready = Queue.new
    release = Queue.new
    results = Queue.new
    workers = 2.times.map { concurrent_recovery_worker(run, ready, release, results) }
    2.times { Timeout.timeout(10) { ready.pop } }
    2.times { release << true }
    workers.each { |worker| raise "Concurrent recovery request timed out" unless worker.join(10) }
    workers.each(&:value)
    2.times.map { results.pop }
  ensure
    2.times { release << true } if release
    workers&.each { |worker| worker.kill.join if worker.alive? }
  end

  def concurrent_recovery_worker(run, ready, release, results)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantContext.with_system_access do
          ready << true
          release.pop
          results << described_class.call(
            issue: Issue.find(issue.id), agent_run: AgentRun.find(run.id), actor: User.find(owner.id)
          )
        end
      end
    end
  end
end
