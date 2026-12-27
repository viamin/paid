# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127203504_remove_redundant_index_for_pg_hero5510")

RSpec.describe RemoveRedundantIndexForPgHero5510 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_coordination_policy_versions_on_coordination_policy_id" }
  let(:covering_name) { "idx_coordination_policy_versions_policy_status_created" }

  def indexes
    connection.indexes(:coordination_policy_versions).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    originally_present = indexes.key?(removed_name)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless originally_present
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM coordination_policy_versions")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM coordination_policy_versions")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  ensure
    if originally_present
      ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless indexes.key?(removed_name)
    elsif indexes.key?(removed_name)
      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    end
  end
end
