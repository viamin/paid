# frozen_string_literal: true

require "rails_helper"

# @spec PARTIAL-CLOSEOUT-070
RSpec.describe PartialCloseouts::AutoAudit do
  self.use_transactional_tests = false

  let(:account) { create(:account) }
  let(:owner) { create(:user, account:) }
  let(:project) { create(:project, account:, created_by: owner, auto_pick_enabled: true) }
  let(:issue) { create(:issue, project:, github_state: "open", paid_state: "completed") }

  before do
    create(:issue, :pull_request, project:, parent_issue: issue, github_number: 12,
      github_state: "closed", pr_review_phase: "merged")
  end

  after { account.destroy! }

  it "admits one successor when two sweeps recover the same pre-start deferral" do
    old = Issues::RequestAcceptanceAudit.call(issue:, actor: owner, origin: :automatic).agent_run
    old.update!(status: "cancelled", completed_at: Time.current,
      external_metadata: { AgentRun::AUTHORIZATION_WITHDRAWN_METADATA_KEY => true })
    ready = Queue.new
    threads = []

    issue.with_lock do
      2.times { threads << sweep_on_separate_connection(ready, account.id, issue.id) }
      wait_for_row_locks(2.times.map { ready.pop })
    end
    results = threads.map do |thread|
      raise "Concurrent audit sweep timed out" unless thread.join(10)

      thread.value
    end

    expect(results.count(&:scheduled?)).to eq(1)
    expect(issue.agent_runs.where(status: "queued").count).to eq(1)
    expect(IssueContinuationRequest.where(issue:, status: "queued").count).to eq(1)
    expect(old.reload).to have_attributes(status: "cancelled", started_at: nil)
    expect(old.continuation_request.reload.status).to eq("consumed")
  ensure
    threads&.each { |thread| thread.kill.join if thread.alive? }
  end

  # @spec PARTIAL-CLOSEOUT-CONFIG-003 PARTIAL-CLOSEOUT-CONFIG-004
  it "observes a committed limit change from another connection despite a populated query cache" do
    run = Issues::RequestAcceptanceAudit.call(issue:, actor: owner).agent_run
    run.update!(status: "failed", completed_at: 2.hours.ago,
      reconciliation: { "acceptance_audit_failure" => { "category" => "transport_error" } })
    account_id = account.id
    project_id = project.id
    writer = nil

    Project.cache do
      # Populate the same lookup cache a prior UI or eligibility read can leave.
      expect(Project.find(project_id).effective_acceptance_audit_max_attempts).to eq(5)
      writer = update_limit_on_separate_connection(account_id, project_id, 1)
      raise "Settings update timed out" unless writer.join(10)
      writer.value

      expect(described_class.maximum_attempts(issue)).to eq(1)
      expect(described_class.call(issue:).code).to eq(:retry_exhausted)
      expect(issue.agent_runs.count).to eq(1)
    end
  ensure
    writer&.kill&.join if writer&.alive?
  end

  private

  def update_limit_on_separate_connection(account_id, project_id, maximum)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        tenant = TenantContext.with_system_access { Account.find(account_id) }
        TenantContext.with(tenant) { Project.find(project_id).update!(acceptance_audit_max_attempts: maximum) }
      end
    end
  end

  def sweep_on_separate_connection(ready, account_id, issue_id)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        account = TenantContext.with_system_access { Account.find(account_id) }
        TenantContext.with(account) do
          ready << connection.select_value("SELECT pg_backend_pid()")
          described_class.call(issue: Issue.find(issue_id))
        end
      end
    end
  end

  def wait_for_row_locks(pids)
    ids = pids.map { |pid| Integer(pid) }.join(",")
    Timeout.timeout(5) do
      loop do
        count = ActiveRecord::Base.connection.select_value(<<~SQL.squish)
          SELECT count(*) FROM pg_stat_activity
          WHERE pid IN (#{ids}) AND wait_event_type = 'Lock'
        SQL
        return if count.to_i == pids.size

        Thread.pass
      end
    end
  end
end
