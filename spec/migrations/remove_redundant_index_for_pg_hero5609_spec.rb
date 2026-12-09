# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127213137_remove_redundant_index_for_pg_hero5609")

RSpec.describe RemoveRedundantIndexForPgHero5609 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_marketplace_entries_on_account_id" }
  let(:covering_name) { "idx_marketplace_entries_scope" }

  def indexes
    connection.indexes(:marketplace_entries).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    initially_present = indexes.key?(removed_name)
    migration.migrate(:down) unless initially_present

    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM marketplace_entries")
    migration.migrate(:up)
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM marketplace_entries")).to eq(count)
    migration.migrate(:down)
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  ensure
    if initially_present
      migration.migrate(:down) unless indexes.key?(removed_name)
    elsif indexes.key?(removed_name)
      migration.migrate(:up)
    end
  end
end
