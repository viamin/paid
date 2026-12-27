# frozen_string_literal: true

require "rails_helper"
require "open3"
require "rbconfig"
require "tmpdir"

class SpecHelperCoverage < Pathname
end

RSpec.describe SpecHelperCoverage, :no_db do
  def run_spec_helper_probe(env, body: "")
    probe_script = <<~RUBY
      require "bundler/setup"
      require "rspec/core"
      require_relative "spec/spec_helper"
      if Object.const_defined?(:SimpleCov)
        SimpleCov.command_name("spec_helper_coverage_probe-\#{Process.pid}")
        SimpleCov.minimum_coverage 0
        SimpleCov.coverage_dir(ENV.fetch("SPEC_HELPER_PROBE_COVERAGE_DIR"))
      end
      puts Object.const_defined?(:SimpleCov)
      puts SimpleCov.merge_timeout if Object.const_defined?(:SimpleCov)
      #{body}
    RUBY

    Dir.mktmpdir("spec-helper-coverage-probe-") do |coverage_directory|
      probe_env = { "FPROF" => nil, "FDOC" => nil, "EVENT_PROF" => nil,
        "RSPEC_IMPACT_COLLECT" => nil, "RSPEC_IMPACT_DISABLED" => nil, "PAID_TIA_DISABLED" => nil }.merge(env)
        .merge("SPEC_HELPER_PROBE_COVERAGE_DIR" => coverage_directory)
      Open3.capture3(probe_env, RbConfig.ruby, "-e", probe_script, chdir: Rails.root.to_s)
    end
  end

  def parent_coverage_resultset
    path = Rails.root.join("coverage/.resultset.json")
    File.binread(path) if File.file?(path)
  end

  def run_framework_preload_probe
    body = <<~'RUBY'
      require "json"
      require "coverage"
      root = File.expand_path(Dir.pwd)
      project_loaded = $LOADED_FEATURES.any? do |path|
        %w[app lib config].any? { |directory| path.start_with?("#{root}/#{directory}/") }
      end
      framework_path = $LOADED_FEATURES.find { |path| path.end_with?("/active_record/base.rb") }
      before = Coverage.peek_result
      application_before_coverage = !Rails.application.nil?
      require_relative "config/environment"
      Rails.application.eager_load!
      extra_engines = $LOADED_FEATURES.any? do |feature|
        feature.match?(%r{/(?:active_storage|action_mailbox|action_text)/engine\.rb\z})
      end
      result = Issues::DependencyCycle.call(Struct.new(:issue).new(nil))
      path = File.join(root, "app/services/issues/dependency_cycle.rb")
      line = File.readlines(path).index { |source| source.include?("return Result.new(path: nil) unless") }
      counts = Coverage.peek_result.fetch(path)
      counts = counts.fetch(:lines) if counts.is_a?(Hash)
      puts "preload_probe=#{JSON.generate(project_loaded: project_loaded,
        application_loaded: application_before_coverage, extra_engines_loaded: extra_engines,
        framework_loaded: !framework_path.nil?,
        framework_covered: framework_path && before.key?(framework_path),
        application_executed: counts.fetch(line).to_i.positive?, no_cycle: !result.cycle?)}"
    RUBY
    run_spec_helper_probe(
      { "COVERAGE" => "true", "RSPEC_IMPACT_COLLECT" => "true",
        "RSPEC_SHARD_INDEX" => "0", "RSPEC_SHARD_COUNT" => "5" }, body: body
    )
  end

  # Keep policy cases in-process; subprocesses check the real startup order.

  describe SpecCoverageDecision do
    it "disables coverage by default for intentional dbless runs" do
      expect(described_class.call(env: { "ALLOW_DBLESS_SPECS" => "true" })).to be(false)
    end

    it "still enables coverage when explicitly requested" do
      expect(described_class.call(env: { "ALLOW_DBLESS_SPECS" => "true", "COVERAGE" => "true" })).to be(true)
    end

    it "disables coverage when explicitly turned off" do
      expect(described_class.call(env: { "ALLOW_DBLESS_SPECS" => "false", "COVERAGE" => "false" })).to be(false)
    end

    it "enables coverage by default in a normal (non-dbless) run" do
      expect(described_class.call(env: {})).to be(true)
    end

    it "disables coverage during mutation sweeps, even when explicitly requested" do
      # Mutant loads spec_helper in its main process via the rspec integration,
      # so ::Mutant is defined at coverage-decision time. Whole-codebase line
      # coverage is meaningless for a scoped mutation run and previously failed
      # the job via the minimum_coverage gate, so SimpleCov must never start.
      expect(described_class.call(env: { "ALLOW_DBLESS_SPECS" => "true", "COVERAGE" => "true" }, mutant_defined: true)).to be(false)
    end

    # @spec TEST-SUITE-040
    it "preloads frameworks only for coverage-enabled collection outside the kill switch" do
      expect(described_class.preload_frameworks?(env: { "RSPEC_IMPACT_COLLECT" => "true" }, coverage_enabled: true)).to be(true)
      expect(described_class.preload_frameworks?(env: {}, coverage_enabled: true)).to be(false)
      expect(described_class.preload_frameworks?(env: { "RSPEC_IMPACT_COLLECT" => "false" }, coverage_enabled: true)).to be(false)
      expect(described_class.preload_frameworks?(env: { "RSPEC_IMPACT_COLLECT" => "true" }, coverage_enabled: false)).to be(false)
      expect(described_class.preload_frameworks?(env: { "RSPEC_IMPACT_COLLECT" => "true", "RSPEC_IMPACT_DISABLED" => "1" }, coverage_enabled: true)).to be(false)
      expect(described_class.preload_frameworks?(env: { "RSPEC_IMPACT_COLLECT" => "true", "PAID_TIA_DISABLED" => "true" }, coverage_enabled: true)).to be(false)
    end
  end

  # @spec TEST-SUITE-004 @spec TEST-SUITE-005
  it "wires SpecCoverageDecision into spec_helper (explicit request enables SimpleCov)" do
    stdout, stderr, status = run_spec_helper_probe(
      { "ALLOW_DBLESS_SPECS" => "true", "COVERAGE" => "true" },
      body: 'puts $LOADED_FEATURES.any? { |path| path.end_with?("/active_record/base.rb") }'
    )

    expect(status.success?).to be(true), stderr
    expect(stderr).not_to include("SimpleCov.add_filter")
    expect(stdout.lines.first.to_s.strip).to eq("true")
    expect(stdout.lines.second.to_s.strip).to eq((2 * 60 * 60).to_s)
    expect(stdout.lines.third.to_s.strip).to eq("false")
  end

  # @spec TEST-SUITE-040 TEST-SUITE-044
  it "isolates and cleans child coverage output instead of contaminating the parent session" do
    parent_before = parent_coverage_resultset
    stdout, stderr, status = run_spec_helper_probe(
      { "ALLOW_DBLESS_SPECS" => "true", "COVERAGE" => "true" },
      body: 'puts "probe_coverage_path=#{SimpleCov.coverage_path}"'
    )
    expect(status.success?).to be(true), stderr
    path = stdout.lines.find { |line| line.start_with?("probe_coverage_path=") }.delete_prefix("probe_coverage_path=").strip
    expect(path).to start_with(File.join(Dir.tmpdir, "spec-helper-coverage-probe-"))
    expect(File.exist?(path)).to be(false)
    expect(parent_coverage_resultset).to eq(parent_before)
  end

  # @spec TEST-SUITE-040
  it "omits preloaded frameworks from native snapshots while covering real application execution" do
    stdout, stderr, status = run_framework_preload_probe

    expect(status.success?).to be(true), stderr
    receipt = JSON.parse(stdout.lines.find { |line| line.start_with?("preload_probe=") }.delete_prefix("preload_probe="))
    expect(receipt).to eq("project_loaded" => false, "application_loaded" => false,
      "extra_engines_loaded" => false, "framework_loaded" => true, "framework_covered" => false,
      "application_executed" => true, "no_cycle" => true)
  end
end
