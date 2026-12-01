#!/usr/bin/env ruby
# frozen_string_literal: true

require "bundler/setup"
require "securerandom"
require "tmpdir"
require "etc"
require_relative "../scripts/lib/rspec_impact/profile"

# Experimental controlled acceptance harness; never merge this branch.
# @spec TEST-SUITE-043 TEST-SUITE-047
root = File.expand_path("..", __dir__)
Dir.chdir(root)
impact = Paid::RspecImpact
impact.check(!impact.disabled?, "disabled")
impact.check(impact::Policy.new(impact.read_json(impact::POLICY_PATH)).enabled?, "disabled")
index = Integer(ENV.fetch("PROFILE_SHARD"), 10)
seed = Integer(ENV.fetch("PROFILE_SEED"), 10)
impact.check(index.between?(0, impact::SHARDS - 1) && seed.between?(0, 2**31 - 1), "invalid_profile_arguments")
impact.check(impact.git(root, "status", "--porcelain").empty?, "dirty_profile_source")
impact.check(!File.exist?("coverage"), "existing_coverage")
sha = impact.revision(impact.git(root, "rev-parse", "HEAD").strip)
selected = JSON.parse(ENV.fetch("TIA_EXPERIMENT_SELECTED_SPECS"))
scope = impact.inventory(root, sha)
full_only = selected == "FULL"
selected = scope if full_only
impact.check(selected.is_a?(Array) && selected.all? { |path| path.is_a?(String) }, "invalid_experimental_inventory")
selected = selected.uniq.sort
impact.check(!selected.empty? && (selected - scope).empty?, "invalid_experimental_inventory")
leg_order = full_only ? %w[full] : %w[full selected]
output = File.join(root, "tmp/test_prof/matched_selection")
impact.check(!File.exist?(output), "existing_profile_output")
FileUtils.mkdir_p(output)
identity = { "source_sha" => sha, "recipe" => impact.recipe(root, sha), "seed" => seed,
  "shard_index" => index, "shard_count" => impact::SHARDS, "ruby" => RUBY_DESCRIPTION,
  "lock_sha256" => Digest::SHA256.file("Gemfile.lock").hexdigest,
  "files" => Paid::RspecShards.select(root: root, count: impact::SHARDS, index: index),
  "tools" => impact::Profile.tool_versions,
  "platform" => RUBY_PLATFORM, "processors" => Etc.nprocessors,
  "resources" => %w[/sys/fs/cgroup/cpu.max /sys/fs/cgroup/memory.max].to_h do |path|
    [ path, File.file?(path) ? File.read(path).strip : "unavailable" ]
  end,
  "memory_total" => File.readlines("/proc/meminfo").find { |line| line.start_with?("MemTotal:") }&.strip,
  "artifact_upload_seconds" => nil,
  "selected_files" => selected, "selection_sha256" => Digest::SHA256.hexdigest(JSON.generate(selected)),
  "leg_order" => leg_order, "cache_conditions" => "same runner; full first; fresh database and Qdrant per leg; no cache reset",
  "full_tia_acceptance" => false, "missed_failure_evidence" => "unknown" }
impact.write_json(File.join(output, "identity.json"), identity)
run = lambda do |environment, log, *command|
  File.open(log, "w") do |file|
    system(environment, "timeout", "--signal=TERM", "--kill-after=30s", "90m", *command, out: file, err: [ :child, :out ])
  end
  $?.exitstatus
end
Dir.mktmpdir("paid-impact-events-", ENV.fetch("RUNNER_TEMP", "/tmp")) do |temporary|
  recorder = File.join(temporary, "profile_events.rb")
  FileUtils.cp(File.join(root, "scripts/lib/rspec_impact/profile_events.rb"), recorder)
  leg_order.each_with_index do |leg, position|
    destination = File.join(output, leg)
    FileUtils.mkdir_p(destination)
    database = "paid_impact_#{SecureRandom.hex(12)}"
    role, role_status = Open3.capture2("psql", "-v", "ON_ERROR_STOP=1", "-d", "postgres", "-Atc",
      "SELECT rolsuper::text || ',' || rolbypassrls::text FROM pg_roles WHERE rolname = current_user")
    impact.check(role_status.success? && role.strip == "false,false", "unsafe_database_role")
    databases, status = Open3.capture2("psql", "-v", "ON_ERROR_STOP=1", "-d", "postgres", "-Atc", "SELECT datname FROM pg_database")
    impact.check(status.success? && !databases.lines.map(&:strip).include?(database), "database_not_fresh")
    environment = impact::Profile.database_environment(database).merge(
      "PAID_TEST_DATABASE" => database, "PAID_DEVELOPMENT_DATABASE" => database,
      "PAID_DEVELOPMENT_CABLE_DATABASE" => database, "COVERAGE" => "true",
      "RSPEC_SHARD_COUNT" => impact::SHARDS.to_s, "RSPEC_SHARD_INDEX" => index.to_s,
      "RSPEC_IMPACT_COLLECT" => "false",
      "QDRANT_URL" => "http://localhost:#{position.zero? ? 6333 : 6335}",
      "TIA_PROFILE_EVENTS" => File.join(destination, "events.jsonl"), "FPROF" => nil, "FDOC" => nil)
    impact.check(system("curl", "--fail", "--silent", "--show-error", "--retry", "10", "--retry-delay", "2",
      "--retry-connrefused", "--max-time", "10", "#{environment.fetch("QDRANT_URL")}/healthz"), "qdrant_unavailable")
    collections, collections_status = Open3.capture2("curl", "--fail", "--silent", "--show-error", "--max-time", "10",
      "#{environment.fetch('QDRANT_URL')}/collections")
    impact.check(collections_status.success? && JSON.parse(collections).fetch("result").fetch("collections").empty?, "qdrant_not_fresh")
    setup_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    setup = run.call(environment, File.join(destination, "setup.log"), "bin/rails", "db:create", "db:schema:load", "ci:bootstrap_test_defaults")
    impact.write_json(File.join(destination, "setup.json"), { "exit_code" => setup,
      "wall_seconds" => Process.clock_gettime(Process::CLOCK_MONOTONIC) - setup_started })
    impact.check(setup == 0, "profile_setup_failed")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    report = "tmp/rspec-shard-#{index}.json"
    files = leg == "selected" ? identity.fetch("files") & selected : identity.fetch("files")
    impact.check(!files.empty?, "empty_experimental_shard")
    command = leg == "selected" ? [ "bin/rspec", *files ] : [ "bin/rspec-shard" ]
    code = run.call(environment, File.join(destination, "rspec.log"), *command, "--seed", seed.to_s,
      "--require", recorder, "--format", "TiaProfileEvents", "--format", "json", "--out", report)
    wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    artifact_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    FileUtils.mv("coverage", File.join(destination, "coverage")) if File.directory?("coverage")
    FileUtils.cp(report, File.join(destination, "report.json")) if File.file?(report)
    impact.write_json(File.join(destination, "execution.json"), { "exit_code" => code, "wall_seconds" => wall, "database" => database,
      "artifact_copy_seconds" => Process.clock_gettime(Process::CLOCK_MONOTONIC) - artifact_started })
    impact.check([ 0, 1 ].include?(code), "profile_execution_failed")
    impact.check(impact.git(root, "rev-parse", "HEAD").strip == sha && impact.git(root, "status", "--porcelain").empty?, "source_mismatch")
  end
end
