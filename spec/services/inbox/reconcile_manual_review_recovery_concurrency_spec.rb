# frozen_string_literal: true

require "rails_helper"
require "timeout"

# @spec OPERATOR-INBOX-002M
RSpec.describe Inbox::ReconcileManualReviewRecovery do
  self.use_transactional_tests = false

  let(:account) { create(:account) }
  let(:owner) { create(:user, account:) }
  let(:project) { create(:project, account:, created_by: owner) }
  let(:source_issue) do
    create(:issue, project:, paid_state: "manual_review",
      manual_review_reason: "Draft PR #92 stopped before review readiness: Container stopped")
  end
  let(:pull_request) do
    create(:issue, :pull_request, project:, parent_issue: source_issue,
      github_number: 92, pr_review_phase: "draft")
  end

  before do
    create(:agent_run, :failed, project:, issue: source_issue, goal: "create_pr",
      pull_request_number: pull_request.github_number, error_message: "Container stopped")
    pull_request.update_columns(pr_review_phase: "ready")
  end

  after { TenantContext.with(account) { account.destroy! } }

  it "serializes the PR endpoint with contended source-hold cleanup" do
    ready = Queue.new
    tenant = account
    number = pull_request.id
    reconciliation = nil

    source_issue.with_lock do
      reconciliation = start_worker(tenant, number, ready)
      wait_for_row_lock(ready.pop)

      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          Issue.find(number).lock!("FOR UPDATE NOWAIT")
        end
      }.to raise_error(ActiveRecord::LockWaitTimeout)
    end
    raise "Recovery reconciliation timed out" unless reconciliation.join(10)

    reconciliation.value
    expect(source_issue.reload.paid_state).to eq("completed")
  ensure
    reconciliation.kill.join if reconciliation&.alive?
  end

  private

  def start_worker(tenant, number, ready)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        TenantContext.with(tenant) do
          ready << connection.select_value("SELECT pg_backend_pid()")
          described_class.call(pull_request: Issue.find(number))
        end
      end
    end
  end

  def wait_for_row_lock(pid)
    Timeout.timeout(5) do
      loop do
        blocked = ActiveRecord::Base.connection.select_value(<<~SQL.squish)
          SELECT EXISTS (SELECT 1 FROM pg_stat_activity
            WHERE pid = #{Integer(pid)} AND wait_event_type = 'Lock')
        SQL
        return if blocked

        Thread.pass
      end
    end
  end
end
