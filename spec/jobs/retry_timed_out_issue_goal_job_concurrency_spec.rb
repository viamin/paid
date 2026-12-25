# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe RetryTimedOutIssueGoalJob do
  self.use_transactional_tests = false

  let(:project) { create(:project, auto_pick_enabled: true) }
  let(:issue) { create(:issue, project:, paid_state: "failed", github_state: "open") }

  before do
    allow(ProjectWorkflowManager).to receive_messages(start_polling: true, stop_polling: true)
  end

  after do
    project.account.destroy!
  end

  # @spec AGENT-RETRY-014 AGENT-RETRY-015
  it "serializes timeout replacement admission with a different-goal Auto-Pick enqueue" do
    timed_out_run = create(:agent_run, :timeout, :create_issue_goal, project:, issue:)
    retry_locked = Queue.new
    release_retry = Queue.new
    auto_pick_backend = Queue.new
    observer = retry_admission_barrier(retry_locked, release_retry)

    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      retry_thread = timeout_retry_thread(timed_out_run.id)
      Timeout.timeout(10) { retry_locked.pop }

      auto_pick_thread = auto_pick_thread(auto_pick_backend)
      wait_for_issue_lock(Timeout.timeout(10) { auto_pick_backend.pop })
      release_retry << true

      join_thread(retry_thread, "Timeout retry")
      join_thread(auto_pick_thread, "Auto-Pick enqueue")

      expect(AgentRun.where(project:, issue:).count).to eq(2)
      expect(timed_out_run.reload.status).to eq("retried")
      expect(AgentRun.where(project:, issue:, status: "queued").sole.goal).to eq("create_issue")
    ensure
      release_retry << true if retry_thread&.alive?
      join_remaining_threads(retry_thread, auto_pick_thread)
    end
  end

  private

  def retry_admission_barrier(locked, release)
    lambda do |event|
      next unless Thread.current[:timeout_retry_admission_barrier]
      next unless issue_lock?(event.payload[:sql])

      Thread.current[:timeout_retry_admission_barrier] = nil
      locked << true
      release.pop
    end
  end

  def timeout_retry_thread(agent_run_id)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Thread.current[:timeout_retry_admission_barrier] = true
        TenantContext.with_system_access { described_class.perform_now(agent_run_id) }
      ensure
        Thread.current[:timeout_retry_admission_barrier] = nil
      end
    end
  end

  def auto_pick_thread(backend)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        backend << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
        TenantContext.with_system_access do
          Issues::EnqueueEligible.call(Issue.find(issue.id), project: Project.find(project.id))
        end
      end
    end
  end

  def issue_lock?(sql)
    sql.include?(%q("issues")) && sql.include?("FOR UPDATE")
  end

  def wait_for_issue_lock(backend_pid)
    Timeout.timeout(10) do
      loop do
        waiting = ActiveRecord::Base.connection.select_value(<<~SQL)
          SELECT EXISTS (
            SELECT 1 FROM pg_stat_activity
            WHERE pid = #{Integer(backend_pid)} AND wait_event_type = 'Lock'
          )
        SQL
        break if ActiveModel::Type::Boolean.new.cast(waiting)

        Thread.pass
      end
    end
  end

  def join_thread(thread, label)
    raise "#{label} timed out" unless thread.join(10)

    thread.value
  end

  def join_remaining_threads(*threads)
    threads.compact.each do |thread|
      next unless thread.alive?

      raise "Test thread did not terminate" unless thread.join(10)
    end
  end
end
