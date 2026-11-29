# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127195543_remove_redundant_index_for_pg_hero5448")

RSpec.describe RemoveRedundantIndexForPgHero5448 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_agent_run_anomalies_on_agent_run_id" }
  let(:covering_name) { "index_agent_run_anomalies_on_agent_run_id_and_metric_name" }

  def indexes
    connection.indexes(:agent_run_anomalies).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # CI loads db/schema.rb, which already omits the removed index, so the
  # migration's pre-state is arranged here and restored afterwards.
  around do |example|
    preexisting = indexes.key?(removed_name)
    connection.add_index :agent_run_anomalies, [ :agent_run_id ], name: removed_name unless preexisting
    example.run
  ensure
    restore_removed_index(preexisting)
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

  private

  def restore_removed_index(preexisting)
    if preexisting
      ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless indexes.key?(removed_name)
    elsif indexes.key?(removed_name)
      connection.remove_index :agent_run_anomalies, name: removed_name
    end
  end
end
