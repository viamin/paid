# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127203911_remove_redundant_index_for_pg_hero5516")

RSpec.describe RemoveRedundantIndexForPgHero5516 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_dependabot_alert_coverages_on_project_id" }
  let(:covering_name) { "idx_on_project_id_alert_number_4aee5d2590" }

  # A test database loaded from db/schema.rb reflects the repaired catalog and
  # lacks the removed index, so arrange the pre-migration duplicate before each
  # example and restore the schema state afterwards regardless of outcome.
  around do |example|
    connection.execute(<<~SQL.squish)
      CREATE INDEX IF NOT EXISTS #{connection.quote_table_name(removed_name)}
      ON dependabot_alert_coverages (project_id)
    SQL
    example.run
  ensure
    connection.execute("DROP INDEX IF EXISTS #{connection.quote_table_name(removed_name)}")
  end

  def indexes
    connection.indexes(:dependabot_alert_coverages).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant index and recreates its definition on rollback" do
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM dependabot_alert_coverages")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM dependabot_alert_coverages")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  end
end
