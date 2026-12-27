# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127210205_remove_redundant_index_for_pg_hero5564")

RSpec.describe RemoveRedundantIndexForPgHero5564 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_feature_intents_on_project_id" }
  let(:covering_name) { "index_feature_intents_on_project_id_and_status" }

  def indexes
    connection.indexes(:feature_intents).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  around do |example|
    provisioned = !indexes.key?(removed_name)
    connection.add_index :feature_intents, :project_id, name: removed_name if provisioned

    example.run
  ensure
    connection.remove_index :feature_intents, name: removed_name if provisioned && indexes.key?(removed_name)
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM feature_intents")
    migration.migrate(:up)
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM feature_intents")).to eq(count)
    migration.migrate(:down)
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
