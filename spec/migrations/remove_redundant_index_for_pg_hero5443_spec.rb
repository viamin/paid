# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127195004_remove_redundant_index_for_pg_hero5443")

RSpec.describe RemoveRedundantIndexForPgHero5443 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_agent_coordination_signals_on_target_agent_run_id" }
  let(:covering_name) { "idx_coordination_signals_target_type" }
  let!(:redundant_index_existed) { indexes.key?(removed_name) }

  before do
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless redundant_index_existed
  end

  after do
    if !redundant_index_existed && indexes.key?(removed_name)
      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    end
  end

  def indexes
    connection.indexes(:agent_coordination_signals).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM agent_coordination_signals")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM agent_coordination_signals")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
