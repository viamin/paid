# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127201021_remove_redundant_index_for_pg_hero5465")

RSpec.describe RemoveRedundantIndexForPgHero5465 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_apple_verification_images_on_account_id" }
  let(:covering_name) { "idx_apple_verification_images_identity" }

  def indexes
    connection.indexes(:apple_verification_images).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "removes only the redundant index and recreates its definition on rollback" do
    connection.add_index :apple_verification_images, :account_id, name: removed_name
    original = definition(indexes.fetch(removed_name))
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM apple_verification_images")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes).not_to have_key(removed_name)
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(connection.select_value("SELECT COUNT(*) FROM apple_verification_images")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(definition(indexes.fetch(removed_name))).to eq(original)
  ensure
    connection.remove_index :apple_verification_images, name: removed_name if indexes.key?(removed_name)
  end
end
