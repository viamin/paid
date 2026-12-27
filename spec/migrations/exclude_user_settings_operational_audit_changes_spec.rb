# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261128145958_exclude_user_settings_operational_audit_changes")

RSpec.describe ExcludeUserSettingsOperationalAuditChanges do
  let(:settings) { create(:user_setting) }
  let(:connection) { ActiveRecord::Base.connection }
  let(:timestamp) { Time.utc(2026, 11, 28, 15) }

  before { migrate(:up) }

  # @spec POSTGRESQL-PERSISTENCE-047
  it "persists cursor advancement without appending audit history" do
    original = history
    state = { "index" => 1, "consumed" => 0, "fingerprint" => "runner:1|runner:2" }
    settings.update_columns(runner_round_robin_state: state, updated_at: timestamp)

    expect(settings.reload.runner_round_robin_state).to eq(state)
    expect(history).to eq(original)
  end

  # @spec POSTGRESQL-PERSISTENCE-047
  it "does not audit timestamp-only touches" do
    original = history
    settings.update_columns(updated_at: timestamp)

    expect(history).to eq(original)
  end

  # @spec POSTGRESQL-PERSISTENCE-047
  it "audits preference changes with timestamp metadata" do
    settings.update_columns(runner_selection_mode: "random", updated_at: timestamp)

    version = history.fetch("h").last
    expect(version.fetch("c")).to eq("runner_selection_mode" => "random")
    expect(version.fetch("ts")).to eq(timestamp.to_i * 1000)
  end

  # @spec POSTGRESQL-PERSISTENCE-047
  it "preserves existing history and restores cursor auditing on rollback" do
    migrate(:down)
    settings.update_columns(runner_round_robin_state: { "index" => 1 })
    original = history
    definition = trigger_definition

    migrate(:up)
    expect(history).to eq(original)
    migrate(:down)
    expect(history).to eq(original)
    expect(trigger_definition).to eq(definition)

    settings.update_columns(runner_round_robin_state: { "index" => 2 })
    expect(history.fetch("h").length).to eq(original.fetch("h").length + 1)
    change = history.fetch("h").last.fetch("c").fetch("runner_round_robin_state")
    expect(JSON.parse(change)).to eq("index" => 2)
  end

  def history
    value = connection.select_value("SELECT log_data FROM user_settings WHERE id = #{settings.id}")
    value.is_a?(String) ? JSON.parse(value) : value
  end

  def trigger_definition
    connection.select_value(<<~SQL)
      SELECT pg_get_triggerdef(oid) FROM pg_trigger
      WHERE tgrelid = 'user_settings'::regclass AND tgname = 'logidze_on_user_settings'
    SQL
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(direction) }
  end
end
