# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe OutcomeFeedbacks::Record do
  self.use_transactional_tests = false

  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:project) { create(:project, account:, created_by: author) }

  before do
    FeatureFlags.enable!(:outcome_feedback, project:)
    original = described_class.call(account:, project:, author:, vote: "negative", target_kind: "project")
    OutcomeFeedbacks::Withdraw.call(feedback: original, actor: author)
  end

  after do
    TenantContext.with_system_access do
      FeatureFlags.disable!(:outcome_feedback, project:)
      connection = ActiveRecord::Base.connection
      connection.transaction do
        # Cleanup is confined to this test account; PostgreSQL rolls back DDL on failure.
        connection.execute("ALTER TABLE outcome_feedback_histories DISABLE TRIGGER outcome_feedback_histories_immutable")
        OutcomeFeedbackHistory.where(account:).delete_all
        OutcomeFeedback.where(account:).delete_all
        account.destroy!
        connection.execute("ALTER TABLE outcome_feedback_histories ENABLE TRIGGER outcome_feedback_histories_immutable")
      end
    end
  end

  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-002
  it "deduplicates concurrent resubmissions into one later generation" do
    submissions = submit_concurrently(%w[negative negative])

    expect(submissions.map(&:id).uniq.size).to eq(1)
    expect(submissions.map(&:generation)).to eq([ 2, 2 ])
    expect(project.outcome_feedback.where(state: "active").count).to eq(1)
    expect(project.outcome_feedback.count).to eq(2)
  end

  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-002
  it "serializes distinct concurrent votes without reusing a withdrawn generation" do
    submissions = submit_concurrently(%w[negative positive])

    expect(submissions.map(&:generation).sort).to eq([ 2, 3 ])
    expect(project.outcome_feedback.where(state: "active").count).to eq(1)
    expect(project.outcome_feedback.order(:generation).pluck(:generation)).to eq([ 1, 2, 3 ])
    expect(project.outcome_feedback.where(state: "withdrawn").count).to eq(2)
  end

  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-002
  it "locks the author before feedback during a concurrent withdrawal" do
    feedback = described_class.call(account:, project:, author:, vote: "negative", target_kind: "project")
    connection_id = Queue.new
    withdrawal = nil

    author.with_lock do
      withdrawal = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          TenantContext.with(account) do
            connection_id << connection.raw_connection.backend_pid
            OutcomeFeedbacks::Withdraw.call(feedback: OutcomeFeedback.find(feedback.id), actor: User.find(author.id))
          end
        end
      end

      wait_for_database_lock(connection_id.pop)
      expect { feedback.reload.lock!("FOR UPDATE NOWAIT") }.not_to raise_error
    end

    result = Timeout.timeout(10) { withdrawal.value }
    expect(result).to be_withdrawn
  ensure
    withdrawal&.kill&.join if withdrawal&.alive?
  end

  private

  def submit_concurrently(votes)
    ready = Queue.new
    start = Queue.new
    threads = votes.map do |vote|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          TenantContext.with(account) do
            actor = User.find(author.id)
            ready << true
            start.pop
            described_class.call(account:, project:, author: actor, vote:, target_kind: "project")
          end
        end
      end
    end

    Timeout.timeout(10) do
      votes.size.times { ready.pop }
      votes.size.times { start << true }
      threads.map(&:value)
    end
  ensure
    threads&.each { |thread| thread.kill.join if thread.alive? }
  end

  def wait_for_database_lock(connection_id)
    Timeout.timeout(10) do
      loop do
        waiting = ActiveRecord::Base.connection.select_value(<<~SQL.squish)
          SELECT wait_event_type = 'Lock'
          FROM pg_stat_activity
          WHERE pid = #{Integer(connection_id)}
        SQL
        break if waiting

        Thread.pass
      end
    end
  end
end
