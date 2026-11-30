# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261128110204_remove_redundant_service_container_metrics_index")

RSpec.describe RemoveRedundantServiceContainerMetricsIndex, :aggregate_failures do
  self.use_transactional_tests = false

  include MigrationSpecHelpers

  let(:migration) { described_class.new }
  let(:connection) { ActiveRecord::Base.connection }
  let(:redundant_index) { described_class::REDUNDANT_INDEX }
  let(:covering_index) { described_class::COVERING_INDEX }
  let(:account) { create(:account) }
  let(:bulk_container) { create(:service_container, account:, name: "metrics-bulk") }
  let(:lookup_container) { create(:service_container, account:, name: "metrics-lookup") }

  around do |example|
    truncate_migration_test_data
    example.run
  ensure
    migration.up if index_names.include?(redundant_index)
    truncate_migration_test_data
  end

  # @spec POSTGRESQL-PERSISTENCE-030
  it "removes the redundant index, retains the covering lookup path, and restores it on rollback" do
    seed_metrics
    migration.up

    expect(index_names).not_to include(redundant_index)
    expect(index_columns(covering_index)).to eq(%w[service_container_id recorded_at])
    expect(lookup_plan).to include(covering_index)

    migration.down

    expect(index_columns(redundant_index)).to eq(%w[service_container_id])

    migration.up

    expect(index_names).not_to include(redundant_index)
    expect(index_columns(covering_index)).to eq(%w[service_container_id recorded_at])
  end

  private

  def index_names
    connection.indexes(:service_container_metrics).map(&:name)
  end

  def index_columns(name)
    connection.indexes(:service_container_metrics).find { |index| index.name == name }.columns
  end

  # A fresh or sparse table can make a sequential scan cheaper than an index
  # probe, so the planner only favors the covering index deterministically
  # once the table is large and the lookup value is selective. Seed that
  # shape and refresh statistics before asserting on the plan.
  def seed_metrics
    insert_metrics bulk_container, 5_000
    insert_metrics lookup_container, 5
    connection.execute("ANALYZE service_container_metrics")
  end

  def insert_metrics(container, rows)
    connection.execute(<<~SQL)
      INSERT INTO service_container_metrics
        (container_id, cpu_percent, created_at, memory_bytes, memory_limit_bytes,
         memory_percent, pids_count, recorded_at, service_container_id, updated_at)
      SELECT #{connection.quote("seed-#{container.name}")}, 25.5, now(), 1073741824,
             4294967296, 25.0, 42, now() - (g * interval '1 minute'),
             #{container.id}, now()
      FROM generate_series(1, #{rows}) AS g
    SQL
  end

  def lookup_plan
    TenantContext.with_system_access do
      connection.select_values(<<~SQL.squish).join("\n")
        EXPLAIN (COSTS OFF)
        SELECT * FROM service_container_metrics
        WHERE service_container_id = #{lookup_container.id}
      SQL
    end
  end
end
