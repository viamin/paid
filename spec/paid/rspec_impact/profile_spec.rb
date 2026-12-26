# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

require_relative "../../../scripts/lib/rspec_impact/profile"

RSpec.describe Paid::RspecImpact::Profile, :no_db do
  let(:profile_directory) { Dir.mktmpdir("impact-profile-spec") }

  before do
    %w[control collected].each { |leg| write_leg(leg) }
    Paid::RspecImpact.write_json(File.join(profile_directory, "identity.json"), { "seed" => 40147 })
    Paid::RspecImpact.write_json(File.join(profile_directory, "collected/export.json"), { "wall_seconds" => 2.0 })
    Paid::RspecImpact.write_json(File.join(profile_directory, "collected/map.json"), {
      "spec_dependencies" => { "spec/example_spec.rb" => [ "app/model.rb" ] } })
  end

  after { FileUtils.remove_entry(profile_directory) }

  def write_leg(leg, id: "./spec/example_spec.rb[1:1]", hits: 1, count: 1, close: true, seed: 40147, exit_code: 0)
    directory = File.join(profile_directory, leg)
    example = { "id" => id, "file_path" => "./spec/example_spec.rb", "status" => "passed" }
    Paid::RspecImpact.write_json(File.join(directory, "report.json"), {
      "seed" => seed, "examples" => [ example ], "summary" => { "example_count" => count, "failure_count" => 0,
        "pending_count" => 0, "errors_outside_of_examples_count" => 0 } })
    Paid::RspecImpact.write_json(File.join(directory, "execution.json"), { "exit_code" => exit_code, "wall_seconds" => leg == "control" ? 10.0 : 15.0 })
    Paid::RspecImpact.write_json(File.join(directory, "coverage/.resultset.json"), {
      "RSpec shard 1/5" => { "coverage" => { "/workspace/app/model.rb" => { "lines" => [ hits, 1, nil ] } } } })
    events = [ { event: "start", expected_examples: 1 }, { event: "example", id: id, file: example.fetch("file_path"), status: "passed" },
      { event: "summary", examples: 1, outside_errors: 0, failures: 0, pending: 0 } ]
    events << { event: "close" } if close
    File.write(File.join(directory, "events.jsonl"), events.map { |event| JSON.generate(event) }.join("\n") + "\n")
  end

  def replace_coverage(leg, paths)
    Paid::RspecImpact.write_json(File.join(profile_directory, leg, "coverage/.resultset.json"), {
      "RSpec shard 1/5" => { "coverage" => paths } })
  end

  # @spec TEST-SUITE-043
  describe ".database_environment" do
    let(:database_env) do
      { "PGHOST" => "localhost", "PGPORT" => "5432", "PGUSER" => "paid_runtime", "PGPASSWORD" => "test-only",
        "DATABASE_URL" => "postgresql://stale/previous" }
    end

    it "pins both Rails connections to the fresh database and runtime role" do
      expect(described_class.database_environment("paid_impact_fresh", env: database_env)).to eq(
        "DATABASE_URL" => "postgresql://paid_runtime:test-only@localhost:5432/paid_impact_fresh",
        "CABLE_DATABASE_URL" => "postgresql://paid_runtime:test-only@localhost:5432/paid_impact_fresh"
      )
    end

    it "escapes credentials without changing them" do
      database_env.merge!("PGUSER" => "paid+runtime", "PGPASSWORD" => "test +@:/?#%")
      url = described_class.database_environment("paid_impact_fresh", env: database_env).fetch("DATABASE_URL")
      connection = URI.parse(url)

      expect(URI.decode_www_form_component(connection.user)).to eq(database_env.fetch("PGUSER"))
      expect(URI.decode_www_form_component(connection.password)).to eq(database_env.fetch("PGPASSWORD"))
      expect(connection.path).to eq("/paid_impact_fresh")
    end

    it "refuses an implicit operating-system database role" do
      database_env.delete("PGUSER")

      expect { described_class.database_environment("paid_impact_fresh", env: database_env) }.to raise_error(KeyError)
    end
  end

  # @spec TEST-SUITE-043 TEST-SUITE-044
  describe ".tool_versions" do
    before do
      status = instance_double(Process::Status, success?: true)
      allow(Open3).to receive(:capture2e) { |tool, _argument| [ "#{tool} 1.0\n", status ] }
    end

    it "records every tool needed by the normal shard" do
      expect(described_class.tool_versions).to eq(
        "node" => "node 1.0", "yarn" => "yarn 1.0", "psql" => "psql 1.0", "ast-grep" => "ast-grep 1.0")
    end

    it "rejects a missing collector tool before profiling" do
      allow(Open3).to receive(:capture2e).with("ast-grep", "--version").and_raise(Errno::ENOENT)
      expect { described_class.tool_versions }.to raise_error(Paid::RspecImpact::Unavailable, "tool_version_unavailable:ast-grep")
    end

    it "rejects an installed tool whose version command fails" do
      status = instance_double(Process::Status, success?: false)
      allow(Open3).to receive(:capture2e).with("ast-grep", "--version").and_return([ "broken", status ])
      expect { described_class.tool_versions }.to raise_error(Paid::RspecImpact::Unavailable, "tool_version_unavailable:ast-grep")
    end
  end

  # @spec TEST-SUITE-044
  it "includes export cost without claiming missed-failure or rollout acceptance" do
    result = described_class.compare(profile_directory, root: "/workspace")
    expect(result).to include("comparable" => true, "collection_overhead_seconds" => 7.0,
      "missed_failure_evidence" => "unknown", "missed_failing_file_fraction" => nil, "full_tia_acceptance" => false)
  end

  # @spec TEST-SUITE-044
  it "rejects ambiguous coverage sessions with an actionable evidence reason" do
    path = File.join(profile_directory, "collected/coverage/.resultset.json")
    coverage = Paid::RspecImpact.read_json(path)
    coverage["coverage_probe"] = coverage.values.first
    Paid::RspecImpact.write_json(path, coverage)
    expect(described_class.compare(profile_directory, root: "/workspace")).to include(
      "comparable" => false, "collection_overhead_seconds" => nil, "evidence_reason" => "ambiguous_coverage")
  end

  # @spec TEST-SUITE-044
  it "rejects an interrupted report before computing a cost comparison" do
    write_leg("collected", count: 2)
    expect(described_class.compare(profile_directory, root: "/workspace")).to include("comparable" => false, "collection_overhead_seconds" => nil)
  end

  # @spec TEST-SUITE-044
  it "rejects different examples even when both processes pass" do
    write_leg("collected", id: "./spec/example_spec.rb[1:2]")
    expect(described_class.compare(profile_directory, root: "/workspace")).to include("comparable" => false, "reasons" => [ "reporter_mismatch" ])
  end

  # @spec TEST-SUITE-044
  it "rejects lost application coverage even when both reporters pass" do
    write_leg("collected", hits: 0)
    expect(described_class.compare(profile_directory, root: "/workspace")).to include("comparable" => false, "reasons" => [ "application_coverage_lost" ])
  end

  # @spec TEST-SUITE-044
  it "rejects a missing finalization event" do
    write_leg("collected", close: false)
    expect(described_class.compare(profile_directory, root: "/workspace")).to include("comparable" => false, "collection_overhead_seconds" => nil)
  end

  # @spec TEST-SUITE-044
  it "rejects a different execution seed" do
    write_leg("collected", seed: 42)
    expect(described_class.compare(profile_directory, root: "/workspace")).to include("comparable" => false, "collection_overhead_seconds" => nil)
  end

  # @spec TEST-SUITE-044
  it "rejects a failed child even when its reporter says passed" do
    write_leg("collected", exit_code: 1)
    expect(described_class.compare(profile_directory, root: "/workspace")).to include("comparable" => false, "collection_overhead_seconds" => nil)
  end

  # @spec TEST-SUITE-044
  it "rejects invalid export timing before reporting savings" do
    Paid::RspecImpact.write_json(File.join(profile_directory, "collected/export.json"), { "wall_seconds" => -1 })
    expect(described_class.compare(profile_directory, root: "/workspace")).to include("comparable" => false, "collection_overhead_seconds" => nil)
  end

  # @spec TEST-SUITE-045
  it "rejects maps that trace the installed dependency cache" do
    Paid::RspecImpact.write_json(File.join(profile_directory, "collected/map.json"), {
      "spec_dependencies" => { "spec/example_spec.rb" => [ "vendor/bundle/ruby/gems/example/lib/example.rb" ] } })
    expect(described_class.compare(profile_directory, root: "/workspace")).to include("comparable" => false, "collection_overhead_seconds" => nil)
  end

  [ "/external/lib/model.rb", "/workspace-other/app/model.rb", "/workspace/spec/fixtures/app/model.rb",
    "/workspace/app/../spec/model.rb" ].each do |path|
    # @spec TEST-SUITE-044
    it "rejects coverage outside the application root: #{path}" do
      %w[control collected].each { |leg| replace_coverage(leg, path => { "lines" => [ 1 ] }) }
      expect(described_class.compare(profile_directory, root: "/workspace")).to include("comparable" => false)
    end
  end

  # @spec TEST-SUITE-044
  it "ignores lost coverage from external libraries" do
    replace_coverage("control", "/workspace/app/model.rb" => { "lines" => [ 1, 1, nil ] },
      "/external/lib/model.rb" => { "lines" => [ 1 ] })
    expect(described_class.compare(profile_directory, root: "/workspace")).to include("comparable" => true)
  end

  # @spec TEST-SUITE-044
  it "compares equivalent normalized application paths" do
    replace_coverage("control", "/workspace/app/models/../model.rb" => { "lines" => [ 1, 1, nil ] })
    replace_coverage("collected", "app/model.rb" => { "lines" => [ 1, 1, nil ] })
    expect(described_class.compare(profile_directory, root: "/workspace")).to include("comparable" => true)
  end
end
