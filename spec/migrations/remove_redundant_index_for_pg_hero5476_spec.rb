# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127201356_remove_redundant_index_for_pg_hero5476")

RSpec.describe RemoveRedundantIndexForPgHero5476 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_billing_periods_on_account_id" }
  let(:covering_name) { "index_billing_periods_on_account_id_and_status" }

  def indexes
    connection.indexes(:billing_periods).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "removes only the redundant index and recreates its definition on rollback" do
    # maintain_test_schema! loads db/schema.rb with this migration already
    # applied, so the pre-migration redundant index must be restored before
    # exercising the up/down behavior.
    connection.add_index :billing_periods, [ :account_id ], name: removed_name unless indexes.key?(removed_name)
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM billing_periods")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM billing_periods")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  ensure
    connection.remove_index :billing_periods, name: removed_name, if_exists: true
  end
end
