# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127202000_remove_redundant_index_for_pg_hero5486")

RSpec.describe RemoveRedundantIndexForPgHero5486 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_chat_session_projects_on_chat_session_id" }
  let(:covering_name) { "index_chat_session_projects_on_chat_session_id_and_project_id" }

  def indexes
    connection.indexes(:chat_session_projects).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  around do |example|
    prepared = !indexes.key?(removed_name)
    migration.migrate(:down) if prepared
    example.run
  ensure
    migration.migrate(:up) if prepared && indexes.key?(removed_name)
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM chat_session_projects")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM chat_session_projects")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  ensure
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless indexes.key?(removed_name)
  end
end
