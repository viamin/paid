# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127205851_remove_redundant_index_for_pg_hero5560")

RSpec.describe RemoveRedundantIndexForPgHero5560 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_forward_work_on_completion" }
  let(:covering_name) { "index_forward_work_on_completion_and_fingerprint" }

  def indexes
    connection.indexes(:feature_intent_forward_work_items).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  around do |example|
    connection.add_index :feature_intent_forward_work_items, :feature_intent_completion_id, name: removed_name
    example.run
  ensure
    connection.remove_index :feature_intent_forward_work_items, name: removed_name if indexes.key?(removed_name)
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM feature_intent_forward_work_items")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM feature_intent_forward_work_items")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  ensure
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless indexes.key?(removed_name)
  end
end
