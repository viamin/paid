# frozen_string_literal: true

# @spec POSTGRESQL-PERSISTENCE-053
class ValidateChatSessionsFeatureIntentForeignKey < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    validate_foreign_key :chat_sessions, :feature_intents, column: :feature_intent_id
  end

  def down
  end
end
