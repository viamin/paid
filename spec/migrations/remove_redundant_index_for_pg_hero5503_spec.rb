# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127203158_remove_redundant_index_for_pg_hero5503")

RSpec.describe RemoveRedundantIndexForPgHero5503 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "idx_on_coordination_experiment_id_73eaaefa30" }
  let(:covering_name) { "idx_coordination_experiment_assignments_unique" }

  before do
    connection.add_index :coordination_experiment_assignments,
      :coordination_experiment_id,
      name: removed_name,
      algorithm: :concurrently
  end

  after do
    connection.remove_index :coordination_experiment_assignments,
      name: removed_name,
      algorithm: :concurrently,
      if_exists: true
  end

  def indexes
    connection.indexes(:coordination_experiment_assignments).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM coordination_experiment_assignments")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM coordination_experiment_assignments")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
