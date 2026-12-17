# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261217105306_remove_redundant_outcome_feedback_history_index_for_pg_hero6411")

RSpec.describe RemoveRedundantOutcomeFeedbackHistoryIndexForPgHero6411 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_outcome_feedback_histories_on_outcome_feedback_id" }
  let(:covering_name) { "idx_on_outcome_feedback_id_occurred_at_22471f19a2" }

  def indexes
    connection.indexes(:outcome_feedback_histories).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "removes only the redundant index and recreates its definition on rollback" do
    initially_present = indexes.key?(removed_name)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless initially_present
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM outcome_feedback_histories")

    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }

    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM outcome_feedback_histories")).to eq(count)

    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }

    expect(definition(indexes.fetch(removed_name))).to eq(original)
  ensure
    if initially_present
      ActiveRecord::Migration.suppress_messages { migration.migrate(:down) } unless indexes.key?(removed_name)
    else
      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) } if indexes.key?(removed_name)
    end
  end
end
