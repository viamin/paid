# frozen_string_literal: true

# @spec POSTGRESQL-PERSISTENCE-051
class ValidateChatSessionsClarifyingQuestionIssueForeignKey < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    validate_foreign_key :chat_sessions, :issues, column: :clarifying_question_issue_id
  end

  def down
  end
end
