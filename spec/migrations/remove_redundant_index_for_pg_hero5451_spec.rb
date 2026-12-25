# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127195929_remove_redundant_index_for_pg_hero5451")

RSpec.describe RemoveRedundantIndexForPgHero5451 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_agent_run_marketplace_entries_on_agent_run_id" }
  let(:covering_name) { "index_agent_run_marketplace_entries_on_run_source_position" }

  def indexes
    connection.indexes(:agent_run_marketplace_entries).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # Schema-loaded test databases already applied this migration, so recreate the
  # pre-migration index first and restore the catalog state the run started from.
  around do |example|
    index_preexisted = indexes.key?(removed_name)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless index_preexisted
    example.run
  ensure
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless indexes.key?(removed_name)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) } unless index_preexisted
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM agent_run_marketplace_entries")
    migration.migrate(:up)
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM agent_run_marketplace_entries")).to eq(count)
    migration.migrate(:down)
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
