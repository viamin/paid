# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261216202950_allow_outcome_feedback_parent_teardown")

RSpec.describe AllowOutcomeFeedbackParentTeardown do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new("AllowOutcomeFeedbackParentTeardown", 20261216202950) }

  around do |example|
    raise "Migration fixture requires test" unless Rails.env.test?
    raise "Migration fixture requires empty feedback tables" if OutcomeFeedback.exists? || OutcomeFeedbackHistory.exists?
    raise "Nontransactional migration fixture cannot hold table locks" unless connection.open_transactions.zero?

    restore = true
    example.run
  ensure
    # No table/data deletion or migration-version reset; restore the constraint
    # and function before the next example, even when a round-trip assertion fails.
    migration.migrate(:up) if restore
  end

  # @spec OUTCOME-FEEDBACK-002 POSTGRESQL-PERSISTENCE-006
  it "restores the old constraint on rollback and safely resumes the cascade migration" do
    migration.migrate(:down)
    expect(feedback_foreign_key.on_delete).to eq(:restrict)
    expect(feedback_foreign_key).to be_validated

    migration.migrate(:up)
    migration.migrate(:up)
    expect(feedback_foreign_key.on_delete).to eq(:cascade)
    expect(feedback_foreign_key).to be_validated
    expect(connection.foreign_keys(:outcome_feedback_histories).count do |key|
      key.to_table == "outcome_feedbacks" && key.column == "outcome_feedback_id"
    end).to eq(1)
    scope_key = connection.foreign_keys(:outcome_feedback_histories).find { |key| key.name == "fk_outcome_feedback_history_scope" }
    expect(scope_key).to be_validated
    expect(scope_key.column).to eq(%w[outcome_feedback_id project_id account_id])
  end

  def feedback_foreign_key
    connection.foreign_keys(:outcome_feedback_histories).find do |key|
      key.to_table == "outcome_feedbacks" && key.column == "outcome_feedback_id"
    end
  end
end
