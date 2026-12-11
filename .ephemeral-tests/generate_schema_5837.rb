# frozen_string_literal: true

# Diagnostic-only: run in the isolated Test Prof PostgreSQL service.
require "digest"
require "json"
require "stringio"

connection = ActiveRecord::Base.connection
raise "Test database required" unless Rails.env.test? && connection.current_database == "paid_test"
raise "Restricted role required" unless connection.select_value("SELECT NOT rolsuper AND NOT rolbypassrls FROM pg_roles WHERE rolname = current_user")
paths = %w[
  app/models/conflict_repair_scope_evidence.rb
  db/migrate/20261129000000_enforce_conflict_repair_scope_evidence_revision.rb
  spec/security/tenant_context_spec.rb
  spec/services/pull_requests/conflict_repair_scope_gate_spec.rb
]
source_hashes = paths.to_h { |path| [ path, Digest::SHA256.file(path).hexdigest ] }
input_schema = Digest::SHA256.file("db/schema.rb").hexdigest
tables = connection.tables.sort
require Rails.root.join(paths[1])
migration = EnforceConflictRepairScopeEvidenceRevision.new
policy = -> { connection.select_value("SELECT with_check FROM pg_policies WHERE schemaname = 'public' AND tablename = 'conflict_repair_scope_evidences' AND policyname = 'tenant_isolation'") }
connection.transaction do
  migration.migrate(:up)
  raise "Revision guard missing" unless policy.call.include?("pre_run_head_sha")
  migration.migrate(:down)
  raise "Rollback retained revision guard" if policy.call.include?("pre_run_head_sha")
  migration.migrate(:up)
  raise "Revision guard not restored" unless policy.call.include?("pre_run_head_sha")
end
raise "Table inventory changed" unless connection.tables.sort == tables
output = StringIO.new
ActiveRecord::SchemaDumper.dump(ActiveRecord::Base.connection_pool, output)
FileUtils.mkdir_p("tmp/test_prof")
File.write("tmp/test_prof/generated-schema-5837.rb", output.string)
File.write("db/schema.rb", output.string)
File.write("tmp/test_prof/schema-generation-5837.json", JSON.pretty_generate(
  head: ENV.fetch("GITHUB_SHA"), environment: Rails.env, database: connection.current_database,
  restricted_role: true, migration_up_down_up_executed: true, source_hashes: source_hashes,
  input_schema_sha256: input_schema, generated_schema_sha256: Digest::SHA256.hexdigest(output.string)
))
