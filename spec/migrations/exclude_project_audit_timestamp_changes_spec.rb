# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261128125912_exclude_project_audit_timestamp_changes")

RSpec.describe ExcludeProjectAuditTimestampChanges do
  let(:project) { create(:project) }
  let(:connection) { ActiveRecord::Base.connection }
  let(:timestamp) { Time.utc(2026, 11, 28, 14) }

  before { migrate(:up) }

  # @spec POSTGRESQL-PERSISTENCE-044
  it "does not append audit history for excluded operational changes with updated_at" do
    original = history
    project.update_columns(last_polled_at: timestamp, last_agent_run_at: timestamp,
      last_github_activity_at: timestamp, last_issue_sync_at: timestamp,
      total_cost_cents: 123, total_tokens_used: 456, updated_at: timestamp)

    expect(history).to eq(original)
  end

  # @spec POSTGRESQL-PERSISTENCE-044
  it "does not append audit history for a timestamp-only touch" do
    original = history
    project.update_columns(updated_at: timestamp)

    expect(history).to eq(original)
  end

  # @spec POSTGRESQL-PERSISTENCE-044
  it "audits business changes with version timestamp metadata" do
    project.update_columns(name: "Renamed project", updated_at: timestamp)

    version = history.fetch("h").last
    expect(version.fetch("c")).to eq("name" => "Renamed project")
    expect(version.fetch("ts")).to eq(timestamp.to_i * 1000)
  end

  # @spec POSTGRESQL-PERSISTENCE-044
  it "continues auditing agent run counters" do
    project.update_columns(agent_runs_count: 2, completed_agent_runs_count: 1, updated_at: timestamp)

    expect(history.fetch("h").last.fetch("c")).to eq(
      "agent_runs_count" => 2, "completed_agent_runs_count" => 1)
  end

  # @spec POSTGRESQL-PERSISTENCE-044
  it "preserves existing history and restores the prior trigger on rollback" do
    migrate(:down)
    project.update_columns(name: "Before migration", updated_at: timestamp)
    original = history
    definition = trigger_definition

    migrate(:up)
    expect(history).to eq(original)
    migrate(:down)
    expect(history).to eq(original)
    expect(trigger_definition).to eq(definition)

    project.update_columns(updated_at: timestamp + 60)
    expect(history.fetch("h").length).to eq(original.fetch("h").length + 1)
    expect(history.fetch("h").last.fetch("c").keys).to eq([ "updated_at" ])
  end

  def history
    value = connection.select_value("SELECT log_data FROM projects WHERE id = #{project.id}")
    value.is_a?(String) ? JSON.parse(value) : value
  end

  def trigger_definition
    connection.select_value(<<~SQL)
      SELECT pg_get_triggerdef(oid) FROM pg_trigger
      WHERE tgrelid = 'projects'::regclass AND tgname = 'logidze_on_projects'
    SQL
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(direction) }
  end
end
