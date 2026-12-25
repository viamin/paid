# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127200626_remove_redundant_index_for_pg_hero5458")

RSpec.describe RemoveRedundantIndexForPgHero5458 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_agent_runs_on_status" }
  let(:covering_name) { "index_agent_runs_on_status_completed_at" }

  def indexes
    connection.indexes(:agent_runs).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  around do |example|
    # CI loads db/schema.rb, which no longer declares the removed index.
    connection.add_index :agent_runs, [ :status ], name: removed_name unless indexes.key?(removed_name)
    example.run
  ensure
    connection.remove_index :agent_runs, name: removed_name if indexes.key?(removed_name)
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM agent_runs")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM agent_runs")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
