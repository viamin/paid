# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127210249_remove_redundant_index_for_pg_hero5565")

RSpec.describe RemoveRedundantIndexForPgHero5565 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_github_installations_on_account_id" }
  let(:covering_name) { "idx_github_installations_on_account_installation" }

  def indexes
    connection.indexes(:github_installations).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # A fresh test database loads this branch's schema, where the migration has
  # already removed the index. Recreate the pre-migration index from main's
  # schema definition (not the migration's own down, which the rollback
  # assertion must verify independently) and restore the starting state after.
  around do |example|
    had_index = indexes.key?(removed_name)
    connection.add_index :github_installations, :account_id, name: removed_name unless had_index
    example.run
  ensure
    still_present = indexes.key?(removed_name)
    connection.remove_index :github_installations, name: removed_name if still_present && !had_index
    connection.add_index :github_installations, :account_id, name: removed_name if had_index && !still_present
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM github_installations")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM github_installations")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
