# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127204533_remove_redundant_index_for_pg_hero5530")

RSpec.describe RemoveRedundantIndexForPgHero5530 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_egress_allowlist_entries_on_project_id" }
  let(:covering_name) { "idx_egress_allowlist_entries_project_enabled" }

  def indexes
    connection.indexes(:egress_allowlist_entries).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  before do
    connection.add_index :egress_allowlist_entries, :project_id, name: removed_name unless indexes.key?(removed_name)
  end

  after do
    connection.remove_index :egress_allowlist_entries, name: removed_name if indexes.key?(removed_name)
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM egress_allowlist_entries")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM egress_allowlist_entries")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
