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
end
