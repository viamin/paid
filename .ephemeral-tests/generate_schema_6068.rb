# frozen_string_literal: true

# Diagnostic only: never execute against an operating database or ship this file.
require "digest"
require "json"
require "stringio"

connection = ActiveRecord::Base.connection
raise "Isolated GitHub test database required" unless ENV["GITHUB_ACTIONS"] == "true" && Rails.env.test? && connection.current_database == "paid_test"
raise "Restricted role required" unless connection.select_value("SELECT NOT rolsuper AND NOT rolbypassrls FROM pg_roles WHERE rolname = current_user")
raise "Fresh evaluation table required" unless connection.select_value("SELECT count(*) FROM facet_confidence_evaluations").zero?
paths = %w[
  db/migrate/20261203032000_add_collection_issue_to_facet_confidence_evaluations.rb
  db/migrate/20261203032100_validate_collection_issue_on_facet_confidence_evaluations.rb
  db/migrate/20261206204832_add_collection_prerequisite_identity_to_facet_confidence_evaluations.rb
]
source_hashes = paths.to_h { |path| [ path, Digest::SHA256.file(path).hexdigest ] }
input_schema = Digest::SHA256.file("db/schema.rb").hexdigest
tables = connection.tables.sort
paths.each { |path| require Rails.root.join(path) }
migrations = [
  AddCollectionIssueToFacetConfidenceEvaluations.new,
  ValidateCollectionIssueOnFacetConfidenceEvaluations.new,
  AddCollectionPrerequisiteIdentityToFacetConfidenceEvaluations.new
]
migrations.each { |migration| migration.migrate(:up) }
raise "Collection owner missing" unless connection.column_exists?(:facet_confidence_evaluations, :collection_issue_id)
raise "Occurrence identity missing" unless connection.column_exists?(:facet_confidence_evaluations, :collection_prerequisite_identity)
validation = connection.select_value(<<~SQL)
  SELECT convalidated FROM pg_constraint
  WHERE conrelid = 'facet_confidence_evaluations'::regclass
    AND confrelid = 'issues'::regclass
    AND pg_get_constraintdef(oid) LIKE 'FOREIGN KEY (collection_issue_id)%'
SQL
raise "Collection foreign key not validated" unless validation == true
migrations.reverse_each { |migration| migration.migrate(:down) }
raise "Rollback retained collection owner" if connection.column_exists?(:facet_confidence_evaluations, :collection_issue_id)
raise "Rollback retained occurrence identity" if connection.column_exists?(:facet_confidence_evaluations, :collection_prerequisite_identity)
migrations.each { |migration| migration.migrate(:up) }
raise "Table inventory changed" unless connection.tables.sort == tables
raise "Evaluation rows created" unless connection.select_value("SELECT count(*) FROM facet_confidence_evaluations").zero?
output = StringIO.new
ActiveRecord::SchemaDumper.dump(ActiveRecord::Base.connection_pool, output)
FileUtils.mkdir_p("tmp/test_prof")
File.write("tmp/test_prof/generated-schema-6068.rb", output.string)
File.write("db/schema.rb", output.string)
File.write("tmp/test_prof/schema-generation-6068.json", JSON.pretty_generate(
  head: ENV.fetch("GITHUB_SHA"), environment: Rails.env, database: connection.current_database,
  restricted_role: true, migration_up_down_up_executed: true, source_hashes: source_hashes,
  input_schema_sha256: input_schema, generated_schema_sha256: Digest::SHA256.hexdigest(output.string)
))
