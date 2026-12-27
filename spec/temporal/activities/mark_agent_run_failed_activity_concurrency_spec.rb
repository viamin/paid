# frozen_string_literal: true

require "rails_helper"
require "timeout"

# @spec OPERATOR-INBOX-002M
RSpec.describe Activities::MarkAgentRunFailedActivity do
  self.use_transactional_tests = false

  let(:account) { create(:account) }
  let(:owner) { create(:user, account:) }
  let(:project) { create(:project, account:, created_by: owner) }
  let(:source_issue) { create(:issue, :in_progress, project:) }
  let(:pull_request) { create(:issue, :pull_request, project:, github_number: 93, pr_review_phase: "draft") }
  let(:producer) do
    create(:agent_run, :running, project:, issue: source_issue, goal: "create_pr",
      pull_request_number: pull_request.github_number)
  end

  before { producer }
  after { TenantContext.with(account) { account.destroy! } }

  it "preserves an independent hold committed while failure finalization waits" do
    ready = Queue.new
    tenant = account
    run_id = producer.id
    failure = nil
    independent_reason = "Owner approval is required for a separate decision."

    source_issue.with_lock do
      failure = start_worker(tenant, run_id, ready)
      wait_for_row_lock(ready.pop)
      source_issue.update!(paid_state: "manual_review", manual_review_reason: independent_reason)
    end
    raise "Failure finalization timed out" unless failure.join(10)

    failure.value
    expect(source_issue.reload).to have_attributes(
      paid_state: "manual_review", manual_review_reason: independent_reason
    )
    expect(producer.reload).to have_attributes(status: "failed", error_message: "Container stopped")
    expect(source_issue.agent_runs.count).to eq(1)
  ensure
    failure.kill.join if failure&.alive?
  end

  private

  def start_worker(tenant, run_id, ready)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        TenantContext.with(tenant) do
          ready << connection.select_value("SELECT pg_backend_pid()")
          described_class.new.execute(agent_run_id: run_id, error: "Container stopped")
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
