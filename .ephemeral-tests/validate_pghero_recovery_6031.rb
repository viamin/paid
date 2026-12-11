# frozen_string_literal: true

# Diagnostic-only: never copied to the canonical PR or operating database.
require "digest"
require "json"
require "stringio"

connection = ActiveRecord::Base.connection
raise "Isolated test database required" unless Rails.env.test? && connection.current_database == "paid_test"
raise "Restricted role required" unless connection.select_value("SELECT NOT rolsuper AND NOT rolbypassrls FROM pg_roles WHERE rolname = current_user")
tables = %w[pghero_overview_findings pghero_overview_repairs]
raise "Empty diagnostic tables required" unless tables.all? { |table| connection.select_value("SELECT count(*) FROM #{connection.quote_table_name(table)}").zero? }
path = "db/migrate/20261202120000_add_recovery_evidence_to_pg_hero_overview_findings.rb"
require Rails.root.join(path)
migration = AddRecoveryEvidenceToPgHeroOverviewFindings.new
columns = { "pghero_overview_findings" => "recovery_evidence", "pghero_overview_repairs" => "acceptance_evidence" }
connection.transaction do
  migration.migrate(:down)
  2.times do |round|
    migration.migrate(:up)
    columns.each do |table, name|
      column = connection.columns(table).find { |entry| entry.name == name }
      raise "Evidence column contract missing" unless column&.type == :jsonb && !column.null && column.comment.present?
    end
    migration.migrate(:down) if round.zero?
  end
end
scanner_path = "db/migrate/20261211120253_add_scanner_closed_at_to_pg_hero_overview_repairs.rb"
require Rails.root.join(scanner_path)
scanner = AddScannerClosedAtToPgHeroOverviewRepairs.new
connection.transaction do
  scanner.migrate(:down)
  scanner.migrate(:up)
  column = connection.columns("pghero_overview_repairs").find { |entry| entry.name == "scanner_closed_at" }
  raise "Scanner closure column missing" unless column&.type == :datetime && column.null
end
output = StringIO.new
ActiveRecord::SchemaDumper.dump(ActiveRecord::Base.connection_pool, output)
FileUtils.mkdir_p("tmp/test_prof")
File.write("tmp/test_prof/generated-schema-6031.rb", output.string)
File.write("tmp/test_prof/migration-6031.json", JSON.pretty_generate(
  head: ENV.fetch("GITHUB_SHA"), environment: Rails.env, database: connection.current_database,
  restricted_role: true, tables_empty_before_down: true, migration_up_down_up: true, scanner_closed_migration_up_down_up: true,
  scanner_migration_sha256: Digest::SHA256.file(scanner_path).hexdigest,
  migration_sha256: Digest::SHA256.file(path).hexdigest,
  input_schema_sha256: Digest::SHA256.file("db/schema.rb").hexdigest,
  generated_schema_sha256: Digest::SHA256.hexdigest(output.string)
))
