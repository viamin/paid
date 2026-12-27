# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127213041_remove_redundant_index_for_pg_hero5608")

RSpec.describe RemoveRedundantIndexForPgHero5608 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_maintenance_findings_on_project_id" }
  let(:covering_name) { "index_maintenance_findings_on_recurring_identity" }

  def indexes
    connection.indexes(:maintenance_findings).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  around do |example|
    initially_present = indexes.key?(removed_name)
    connection.add_index :maintenance_findings, :project_id, name: removed_name, if_not_exists: true
    example.run
  ensure
    connection.remove_index :maintenance_findings, name: removed_name, if_exists: true unless initially_present
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM maintenance_findings")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM maintenance_findings")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  ensure
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless indexes.key?(removed_name)
  end
end
