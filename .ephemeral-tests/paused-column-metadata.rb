# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "digest"

raise "Isolated hosted test only" unless ENV["GITHUB_ACTIONS"] == "true" && ENV["RAILS_ENV"] == "test"

ENV["GOOD_JOB_BOOTSTRAP_ON_START"] = "false"
ENV["GOOD_JOB_EXECUTION_MODE"] = "external"

require File.expand_path("../config/environment", __dir__)

pool = ActiveRecord::Base.connection_pool
connection = ActiveRecord::Base.connection
raise "Wrong isolated database" unless connection.current_database == ENV.fetch("PAID_TEST_DATABASE") &&
  connection.current_database == "paid_test"

version = 20_261_209_003_710
context = pool.migration_context
versions = context.get_all_versions
raise "Already applied; inspect instead" if versions.include?(version)

comment = -> { connection.columns(:issues).find { |column| column.name == "paused" }.comment }
original = comment.call
raise "Unexpected column contract" unless original.include?("PR review/escalation automation is not yet gated")

rows = connection.select_value("SELECT count(*) FROM issues").to_i
dump = lambda do
  output = StringIO.new
  ActiveRecord::SchemaDumper.dump(pool, output)
  output.string
end
baseline = dump.call
context.run(:up, version)
raise "New contract absent" unless comment.call.include?("PR scans and unclaimed automatic PR repairs")

context.run(:down, version)
raise "Rollback changed metadata" unless comment.call == original && context.get_all_versions.sort == versions.sort
raise "Rollback changed schema" unless dump.call == baseline

context.run(:up, version)
raise "Rows changed" unless connection.select_value("SELECT count(*) FROM issues").to_i == rows

schema = dump.call
File.write(Rails.root.join("db/schema.rb"), schema)
output = Rails.root.join("tmp/test_prof")
FileUtils.mkdir_p(output)
File.write(output.join("schema.rb"), schema)
proof = {
  revision: ENV.fetch("GITHUB_SHA"), database: connection.current_database,
  version: version, up_down_up_passed: true, issue_rows_preserved: true,
  full_schema_rollback_byte_exact: true, schema_sha256: Digest::SHA256.hexdigest(schema)
}
File.write(output.join("migration-proof.json"), JSON.pretty_generate(proof))
puts JSON.generate(proof)
