# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261216221737_enforce_outcome_feedback_reference_scope")

RSpec.describe EnforceOutcomeFeedbackReferenceScope do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:fixture) { {} }
  let(:migration) { described_class.new("EnforceOutcomeFeedbackReferenceScope", 20261216221737) }

  around do |example|
    qualified = false
    qualify_fixture!
    qualified = true
    example.run
  ensure
    restore_fixture! if qualified
  end

  # @spec OUTCOME-FEEDBACK-002 POSTGRESQL-PERSISTENCE-006
  it "rejects legacy mismatches without rewriting rows and resumes after cleanup" do
    migration.migrate(:down)
    insert_legacy_mismatch!

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::InvalidForeignKey)
    TenantContext.with_system_access { expect(OutcomeFeedback.exists?(fixture[:invalid_id])).to be(true) }
    remove_invalid_feedback!
    migration.migrate(:up)
    migration.migrate(:up)

    expect(scope_keys.size).to eq(5)
    expect(scope_keys).to all(be_validated)
  end

  private

  def qualify_fixture!
    unless Rails.env.test? && connection.current_database.match?(/\Apaid_test(?:_|\z)/)
      raise "Migration fixture requires a dedicated Paid test database"
    end
    raise "Migration fixture requires no open transaction" unless connection.open_transactions.zero?

    count = TenantContext.with_system_access { OutcomeFeedback.count + OutcomeFeedbackHistory.count }
    raise "Migration fixture requires empty feedback tables" unless count.zero?
  end

  def insert_legacy_mismatch!
    TenantContext.with_system_access do
      fixture[:own] = create(:account)
      author = create(:user, account: fixture[:own])
      fixture[:foreign] = create(:account)
      project = create(:project, account: fixture[:foreign])
      fixture[:invalid_id] = connection.select_value(<<~SQL)
        INSERT INTO outcome_feedbacks
          (account_id, project_id, author_id, target_kind, target_key, vote, submitted_at, created_at, updated_at)
        VALUES
          (#{fixture[:own].id}, #{project.id}, #{author.id}, 'project', 'legacy-scope', 'positive', now(), now(), now())
        RETURNING id
      SQL
    end
  end

  def remove_invalid_feedback!
    TenantContext.with_system_access do
      connection.execute("DELETE FROM outcome_feedbacks WHERE id = #{connection.quote(fixture[:invalid_id])}") if fixture[:invalid_id]
    end
    fixture[:invalid_id] = nil
  end

  def restore_fixture!
    remove_invalid_feedback!
    begin
      migration.migrate(:up)
    ensure
      TenantContext.with_system_access do
        fixture[:own]&.destroy!
        fixture[:foreign]&.destroy!
      end
    end
  end

  def scope_keys
    %i[outcome_feedbacks outcome_feedback_histories].flat_map { |table| connection.foreign_keys(table) }
      .select { |key| key.name.start_with?("fk_outcome_feedback_") && key.name.end_with?("_scope") }
  end
end
