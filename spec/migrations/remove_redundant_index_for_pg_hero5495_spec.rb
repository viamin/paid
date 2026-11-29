# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127202616_remove_redundant_index_for_pg_hero5495")

RSpec.describe RemoveRedundantIndexForPgHero5495 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "idx_on_configuration_experiment_id_54cb3ed654" }
  let(:covering_name) { "index_config_experiment_variants_on_experiment_and_control" }

  # CI prepares the test database from db/schema.rb, which no longer defines
  # the redundant index, so the pre-migration catalog is recreated here and
  # dropped afterward to leave the canonical schema in place.
  around do |example|
    connection.add_index :configuration_experiment_variants, [ :configuration_experiment_id ],
      name: removed_name, if_not_exists: true
    example.run
  ensure
    connection.remove_index :configuration_experiment_variants, name: removed_name, if_exists: true
  end

  def indexes
    connection.indexes(:configuration_experiment_variants).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM configuration_experiment_variants")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM configuration_experiment_variants")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
