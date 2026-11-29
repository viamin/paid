# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127205728_remove_redundant_index_for_pg_hero5558")

RSpec.describe RemoveRedundantIndexForPgHero5558 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_feature_intent_facets_on_account_id" }
  let(:covering_name) { "idx_on_account_id_feature_intent_id_22e10796a9" }

  def indexes
    connection.indexes(:feature_intent_facets).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # Schema-loaded test databases start without the removed index because the
  # canonical db/schema.rb no longer defines it, so the pre-migration state is
  # constructed here and the canonical post-migration state is restored after.
  around do |example|
    connection.add_index :feature_intent_facets, [ :account_id ], name: removed_name unless indexes.key?(removed_name)
    example.run
  ensure
    connection.remove_index :feature_intent_facets, name: removed_name if indexes.key?(removed_name)
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM feature_intent_facets")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM feature_intent_facets")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
