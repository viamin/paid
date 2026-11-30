# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127200807_remove_redundant_index_for_pg_hero5460")

RSpec.describe RemoveRedundantIndexForPgHero5460 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_api_usage_attempts_on_project_id" }
  let(:covering_name) { "idx_api_usage_attempts_project_created" }

  def indexes
    connection.indexes(:api_usage_attempts).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  around do |example|
    connection.add_index :api_usage_attempts, [ :project_id ], name: removed_name unless indexes.key?(removed_name)
    example.run
  ensure
    connection.remove_index :api_usage_attempts, name: removed_name, if_exists: true
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM api_usage_attempts")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM api_usage_attempts")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
