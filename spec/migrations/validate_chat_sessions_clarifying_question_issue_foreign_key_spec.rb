# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127193736_validate_chat_sessions_clarifying_question_issue_foreign_key")

RSpec.describe ValidateChatSessionsClarifyingQuestionIssueForeignKey do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }

  def reference
    connection.foreign_keys(:chat_sessions).find { |key| key.column == "clarifying_question_issue_id" }
  end

  around do |example|
    original = reference
    connection.remove_foreign_key :chat_sessions, column: :clarifying_question_issue_id
    connection.add_foreign_key :chat_sessions, :issues,
      column: :clarifying_question_issue_id, name: original.name, validate: false
    connection.transaction do
      example.run
      raise ActiveRecord::Rollback
    end
  ensure
    connection.validate_foreign_key :chat_sessions, :issues,
      column: :clarifying_question_issue_id if original&.validated?
  end

  # @spec POSTGRESQL-PERSISTENCE-017
  it "validates existing references without changing their definition or rows" do
    original = reference.to_h
    count = connection.select_value("SELECT COUNT(*) FROM chat_sessions")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(reference).to be_validated
    expect(reference.to_h).to eq(original.merge(options: original.fetch(:options).merge(validate: true)))
    expect(connection.select_value("SELECT COUNT(*) FROM chat_sessions")).to eq(count)
  end

  # @spec POSTGRESQL-PERSISTENCE-017
  it "preserves validation and the foreign key on rollback without revalidating" do
    validation_statements = []
    watcher = lambda do |_name, _started, _finished, _unique_id, payload|
      validation_statements << payload[:sql] if payload[:sql].include?("VALIDATE CONSTRAINT")
    end

    ActiveRecord::Migration.suppress_messages do
      migration.migrate(:up)
      ActiveSupport::Notifications.subscribed(watcher, "sql.active_record") do
        migration.migrate(:down)
      end
    end

    expect(validation_statements).to be_empty
    expect(reference).to be_validated
  end
end
