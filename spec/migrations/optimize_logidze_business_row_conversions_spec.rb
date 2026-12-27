# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261128141910_optimize_logidze_business_row_conversions")

RSpec.describe OptimizeLogidzeBusinessRowConversions do
  let(:connection) { ActiveRecord::Base.connection }

  before { migrate(:up) }

  # @spec POSTGRESQL-PERSISTENCE-046
  it "does not convert the journal while recording a business change" do
    project = create(:project)
    install_conversion_guard

    expect do
      connection.transaction(requires_new: true) do
        connection.select_value("SELECT to_jsonb(projects) FROM projects WHERE id = #{project.id}")
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /Audit journal reached a business-row conversion/)

    project.update_columns(name: "Recorded without journal conversion")
    history = JSON.parse(connection.select_value("SELECT log_data::text FROM projects WHERE id = #{project.id}"))
    expect(history.fetch("h").last.fetch("c").fetch("name")).to eq("Recorded without journal conversion")
  end

  # @spec POSTGRESQL-PERSISTENCE-046
  it "preserves typed history, filtering, compaction, debounce and detached behavior" do
    original = Rails.root.join("db/functions/logidze_logger_v05.sql").read
      .sub("FUNCTION logidze_logger()", "FUNCTION pg_temp.logidze_logger_original()")
    fixture = Rails.root.join("spec/fixtures/sql/logidze_history_compatibility.sql").read
    result = connection.execute(fixture.sub("-- ORIGINAL_LOGGER_FUNCTION", original))
    report = JSON.parse(result.getvalue(0, 0))

    expect(report).to include("passed" => true, "checks" => 90, "overflow_fallback_exercised" => true)
    expect(report.fetch("scenarios").size).to eq(18)
  end

  # @spec POSTGRESQL-PERSISTENCE-046
  it "restores the previous function without rewriting existing history" do
    migrate(:down)
    project = create(:project)
    history = project_history(project)
    triggers = audit_triggers
    migrate(:up)
    expect(function_definition).to include("-- version: 6")
    expect(project_history(project)).to eq(history)
    expect(audit_triggers).to eq(triggers)

    migrate(:down)
    expect(function_definition).to include("-- version: 5")
    expect(project_history(project)).to eq(history)
    expect(audit_triggers).to eq(triggers)
    project.update_columns(name: "Still audited")
    expect(JSON.parse(project_history(project)).fetch("h").last.fetch("c").fetch("name")).to eq("Still audited")
  end

  def install_conversion_guard
    connection.execute(<<~SQL)
      CREATE SCHEMA logidze_conversion_guard;
      CREATE FUNCTION logidze_conversion_guard.to_jsonb(anyelement) RETURNS jsonb AS $guard$
      DECLARE value jsonb;
      BEGIN
        value := pg_catalog.to_jsonb($1);
        IF jsonb_typeof(value) = 'object' AND value ? 'log_data'
          AND value->'log_data' <> 'null'::jsonb THEN
          RAISE EXCEPTION 'Audit journal reached a business-row conversion';
        END IF;
        RETURN value;
      END;
      $guard$ LANGUAGE plpgsql;
      SET LOCAL search_path = logidze_conversion_guard, public, pg_catalog;
    SQL
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(direction) }
  end

  def project_history(project)
    connection.select_value("SELECT log_data::text FROM projects WHERE id = #{project.id}")
  end

  def audit_triggers
    connection.select_rows(<<~SQL)
      SELECT oid, pg_get_triggerdef(oid) FROM pg_trigger
      WHERE tgfoid = 'public.logidze_logger()'::regprocedure
      ORDER BY oid
    SQL
  end

  def function_definition
    connection.select_value("SELECT pg_get_functiondef('public.logidze_logger()'::regprocedure)")
  end
end
