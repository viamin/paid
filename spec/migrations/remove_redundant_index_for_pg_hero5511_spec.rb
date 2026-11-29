# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127203554_remove_redundant_index_for_pg_hero5511")

RSpec.describe RemoveRedundantIndexForPgHero5511 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_decision_record_links_on_decision_record_id" }
  let(:covering_name) { "index_decision_record_links_on_record_and_linkable_and_type" }

  def indexes
    connection.indexes(:decision_record_links).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  around do |example|
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    example.run
  ensure
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) } if indexes.key?(removed_name)
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM decision_record_links")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM decision_record_links")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
