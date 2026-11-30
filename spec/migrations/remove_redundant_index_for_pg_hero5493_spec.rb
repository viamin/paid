# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127202449_remove_redundant_index_for_pg_hero5493")

RSpec.describe RemoveRedundantIndexForPgHero5493 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_configuration_bundles_on_project_id" }
  let(:covering_name) { "index_config_bundles_on_project_status" }

  def indexes
    connection.indexes(:configuration_bundles).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { migration.migrate(direction) }
  end

  # CI loads the test database from db/schema.rb at head, where this migration
  # is already applied: roll back to establish the pre-migration catalog the
  # example exercises, and restore head state afterwards.
  around do |example|
    migrate(:down) unless indexes.key?(removed_name)
    example.run
  ensure
    migrate(:up) if indexes.key?(removed_name)
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM configuration_bundles")
    migrate(:up)
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM configuration_bundles")).to eq(count)
    migrate(:down)
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
