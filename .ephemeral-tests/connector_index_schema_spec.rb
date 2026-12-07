# frozen_string_literal: true

require "rails_helper"
require "open3"
require "fileutils"
require Rails.root.join("db/migrate/20261127205044_remove_redundant_index_for_pg_hero5541")

RSpec.describe "Connector index schema export" do
  self.use_transactional_tests = false

  it "applies the retained migration and exports the Rails-generated primary schema" do
    expect(Rails.env).to be_test
    expect(ENV.fetch("GITHUB_ACTIONS")).to eq("true")
    connection = ActiveRecord::Base.connection
    expect(connection.current_database).to eq("paid_test")
    original = connection.indexes(:external_connector_events).to_h { |index| [ index.name, index ] }
    legacy = "index_external_connector_events_on_project_id"
    coverer = "idx_connector_events_project_external_id"
    rows = connection.select_all("SELECT * FROM external_connector_events ORDER BY id").to_a
    migration = RemoveRedundantIndexForPgHero5541.new
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    remaining = connection.indexes(:external_connector_events)
    expect(remaining.map(&:name)).to match_array(original.keys - [ legacy ])
    expect(remaining.find { |index| index.name == coverer }.valid?).to be(true)
    expect(connection.select_all("SELECT * FROM external_connector_events ORDER BY id").to_a).to eq(rows)

    output, error, status = Open3.capture3("bundle", "exec", "rails", "db:schema:dump")
    expect(status.success?).to be(true), "#{output}#{error}"
    destination = Rails.root.join("tmp/test_prof")
    FileUtils.mkdir_p(destination)
    FileUtils.cp(Rails.root.join("db/schema.rb"), destination.join("generated-primary-schema.rb"))
  end
end
