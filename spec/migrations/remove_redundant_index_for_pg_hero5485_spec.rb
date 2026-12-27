# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127201916_remove_redundant_index_for_pg_hero5485")

RSpec.describe RemoveRedundantIndexForPgHero5485 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_chat_messages_on_chat_session_id" }
  let(:covering_name) { "index_chat_messages_on_chat_session_id_and_created_at" }

  def indexes
    connection.indexes(:chat_messages).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # db/schema.rb already reflects the removal, so recreate the pre-migration
  # catalog before the example and restore the schema state afterward.
  around do |example|
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless indexes.key?(removed_name)
    example.run
  ensure
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) } if indexes.key?(removed_name)
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM chat_messages")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM chat_messages")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
