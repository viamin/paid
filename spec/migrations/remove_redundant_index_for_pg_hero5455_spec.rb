# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127200445_remove_redundant_index_for_pg_hero5455")

RSpec.describe RemoveRedundantIndexForPgHero5455 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_agent_runs_on_project_id_and_goal" }
  let(:covering_name) { "index_agent_runs_cycle_analysis_lookup" }

  def indexes
    connection.indexes(:agent_runs).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  def add_removed_index
    connection.add_index :agent_runs, [ :project_id, :goal ],
      name: removed_name, algorithm: :concurrently
  end

  def remove_removed_index
    connection.remove_index :agent_runs, name: removed_name, algorithm: :concurrently, if_exists: true
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "removes only the redundant index and recreates its definition on rollback" do
    add_removed_index
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM agent_runs")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM agent_runs")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  ensure
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless indexes.key?(removed_name)
    remove_removed_index
  end
end
