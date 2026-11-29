# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127195703_remove_redundant_index_for_pg_hero5449")

RSpec.describe RemoveRedundantIndexForPgHero5449 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_agent_run_anomalies_on_project_id" }
  let(:covering_name) { "index_agent_run_anomalies_on_project_id_and_created_at" }

  # CI schema-loads the database at the post-migration state, so recreate the
  # removed index before the example and restore that state afterwards.
  around do |example|
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless indexes.key?(removed_name)
    example.run
  ensure
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) } if indexes.key?(removed_name)
  end

  def indexes
    connection.indexes(:agent_run_anomalies).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM agent_run_anomalies")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM agent_run_anomalies")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
