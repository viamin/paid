# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127202530_remove_redundant_index_for_pg_hero5494")

RSpec.describe RemoveRedundantIndexForPgHero5494 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "idx_on_configuration_experiment_id_6532d1a5ed" }
  let(:covering_name) { "index_config_experiment_assignments_unique" }

  def indexes
    connection.indexes(:configuration_experiment_assignments).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # db:schema:load (CI) stamps this migration as applied and omits the removed
  # index, so replay the migration's down direction first to restore the
  # pre-migration catalog. The ensure drops the index again so later specs in
  # the same process see the committed head schema.
  around do |example|
    ActiveRecord::Migration.suppress_messages do
      migration.migrate(:down) unless indexes.key?(removed_name)
      example.run
    ensure
      migration.migrate(:up) if indexes.key?(removed_name)
    end
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM configuration_experiment_assignments")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM configuration_experiment_assignments")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
