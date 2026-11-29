# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127201643_remove_redundant_index_for_pg_hero5480")

RSpec.describe RemoveRedundantIndexForPgHero5480 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_chat_diagram_comments_on_chat_diagram_id" }
  let(:covering_name) { "index_chat_diagram_comments_on_chat_diagram_id_and_created_at" }

  def indexes
    connection.indexes(:chat_diagram_comments).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  around do |example|
    connection.add_index :chat_diagram_comments, :chat_diagram_id, name: removed_name unless indexes.key?(removed_name)
    example.run
  ensure
    connection.remove_index :chat_diagram_comments, name: removed_name if indexes.key?(removed_name)
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM chat_diagram_comments")
    migrated_up = false
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    migrated_up = true
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM chat_diagram_comments")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    migrated_up = false
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  ensure
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } if migrated_up
  end
end
