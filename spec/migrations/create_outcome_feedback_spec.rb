# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261210102000_create_outcome_feedback")

RSpec.describe CreateOutcomeFeedback do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new("CreateOutcomeFeedback", 20261210102000) }

  around do |example|
    raise "Migration fixture requires the test environment" unless Rails.env.test?

    connection.transaction(requires_new: true) do
      %w[outcome_feedback_histories outcome_feedbacks].each do |table|
        next unless connection.data_source_exists?(table)

        count = TenantContext.with_system_access do
          connection.select_value("SELECT COUNT(*) FROM #{connection.quote_table_name(table)}").to_i
        end
        raise "Migration fixture requires empty feedback tables" unless count.zero?

        connection.drop_table(table)
      end
      connection.execute("DROP FUNCTION IF EXISTS prevent_outcome_feedback_history_mutation()")
      clear_schema_metadata!
      example.run
      raise ActiveRecord::Rollback
    end
  ensure
    clear_schema_metadata!
  end

  # @spec OUTCOME-FEEDBACK-002 POSTGRESQL-PERSISTENCE-006
  it "reapplies after rollback without leaving an orphan history function" do
    migration.migrate(:up)
    migration.migrate(:down)

    expect(connection.select_value("SELECT to_regprocedure('prevent_outcome_feedback_history_mutation()')")).to be_nil
    expect { migration.migrate(:up) }.not_to raise_error
    expect(connection.data_source_exists?("outcome_feedbacks")).to be(true)
    expect(connection.data_source_exists?("outcome_feedback_histories")).to be(true)
  end

  private

  def clear_schema_metadata!
    connection.schema_cache.clear!
    OutcomeFeedback.reset_column_information
    OutcomeFeedbackHistory.reset_column_information
  end
end
