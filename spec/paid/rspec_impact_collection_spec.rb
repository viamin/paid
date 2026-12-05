# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "open3"
require "rbconfig"
require "fileutils"
require "crystalball/ci"
require_relative "../../scripts/lib/rspec_impact/collection"

RSpec.describe Paid::RspecImpact do
  let(:directory) { Dir.mktmpdir("impact-collection") }
  let(:root) { File.join(directory, "repo") }
  let(:hook) { File.expand_path("../../scripts/lib/rspec_impact/collection_hook.rb", __dir__) }

  around do |example|
    FileUtils.mkdir_p(root)
    example.run
  ensure
    FileUtils.remove_entry(directory)
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("RSPEC_IMPACT_DISABLED").and_return("0")
    allow(ENV).to receive(:[]).with("PAID_TIA_DISABLED").and_return(nil)
  end

  def git(*args)
    out, error, status = Open3.capture3("git", "-C", root, *args)
    raise error unless status.success?

    out.strip
  end

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(File.join(root, path)))
    File.write(File.join(root, path), content)
  end

  def setup_source
    git("init", "-q", "-b", "main")
    git("config", "user.name", "Collection fixture")
    git("config", "user.email", "fixture@example.invalid")
    policy = JSON.parse(File.read(File.expand_path("../../.github/test-impact-policy.json", __dir__))).merge("mode" => "shadow")
    write(Paid::RspecImpact::POLICY_PATH, JSON.generate(policy))
    %w[Gemfile.lock .tool-versions .github/workflows/ci.yml .github/workflows/test-impact-baseline.yml scripts/lib/rspec_shards.rb scripts/lib/rspec_impact.rb
      spec/rails_helper.rb spec/support/spec_coverage_decision.rb bin/rspec-shard bin/rspec-impact bin/prepare-test-bundle].each { |path| write(path, "# recipe fixture\n") }
    write(".rspec", "--require spec_helper\n")
    write("spec/spec_helper.rb", "require 'simplecov'; SimpleCov.coverage_dir(ENV.fetch('PROBE_COVERAGE')); SimpleCov.start\n")
    write("app/shared.rb", "module SharedProbe; def self.value; 'original'; end; end\n")
    write("spec/a_spec.rb", <<~RUBY)
      require_relative '../app/shared'
      RSpec.describe 'context setup' do
        before(:context) { @value = SharedProbe.value }
        context 'nested' do
          it('uses shared state') { expect(@value).to eq('original') }
        end
      end
    RUBY
    %w[b c d e].each { |name| write("spec/#{name}_spec.rb", "RSpec.describe('#{name}') { it('passes') { expect(true).to be(true) } }\n") }
    files = Dir.chdir(root) { Dir.glob("**/*", File::FNM_DOTMATCH).select { |path| File.file?(path) && !path.start_with?(".git/") } }
    git("add", "--", *files)
    git("commit", "-qm", "full collection fixture")
    git("rev-parse", "HEAD")
  end

  def collect_shards(source)
    context = { "GITHUB_SHA" => source, "GITHUB_RUN_ID" => "41", "GITHUB_RUN_ATTEMPT" => "1" }
    5.times.map do |index|
      scope = Paid::RspecShards.select(root: root, count: 5, index: index)
      report = File.join(directory, "report-#{index}.json")
      env = context.merge("RSPEC_IMPACT_COLLECT" => "true", "RSPEC_IMPACT_DISABLED" => "0", "PAID_TIA_DISABLED" => nil,
        "RSPEC_SHARD_INDEX" => index.to_s,
        "PROBE_COVERAGE" => File.join(directory, "coverage-#{index}"))
      output, status = Open3.capture2e(env, RbConfig.ruby, "-S", "rspec", "-I", "spec", "--require", hook,
        "--format", "json", "--out", report, *scope, chdir: root)
      expect(status).to be_success, output
      timing = JSON.parse(File.read(File.join(root, "tmp/rspec-impact-collection-#{index}.json")))
      expect(timing.fetch("collector")).to eq("Crystalball::MapGenerator::CallStrategy")
      destination = File.join(directory, "map-#{index}.json")
      Paid::RspecImpact.export(root: root, index: index, report: report, output: destination, context: context)
      destination
    end
  end

  def add_source_inspection_guard
    guard = "spec/mcp/tools/base_tool_no_system_access_spec.rb"
    write(guard, <<~RUBY)
      RSpec.describe 'source inspection' do
        it 'rejects a system access bypass' do
          expect(File.read('app/shared.rb')).not_to include('TenantContext.with_system_access')
        end
      end
    RUBY
    git("add", "--", guard)
    git("commit", "-qm", "source inspection fixture")
    guard
  end

  # @spec TEST-SUITE-042 TEST-SUITE-034 TEST-SUITE-037 TEST-SUITE-041
  it "exports five real reporter-bound shards and catches an injected context-only dependency regression" do
    source = setup_source
    paths = collect_shards(source)
    evidence = { map_paths: paths, recipe: described_class.recipe(root, source), collection_id: "41:1",
      shard_count: 5, expected_spec_files: described_class.inventory(root, source), max_age_seconds: 600 }
    write("app/shared.rb", "module SharedProbe; def self.value; 'regression'; end; end\n")
    git("add", "--", "app/shared.rb")
    git("commit", "-qm", "injected context regression")
    prediction = Crystalball::CI::Prediction.call(repository: root, baseline_sha: source,
      candidate_sha: git("rev-parse", "HEAD"), evidence: evidence)
    expect(prediction).to include(status: "selected", spec_files: [ "spec/a_spec.rb" ])
    output, status = Open3.capture2e({ "PROBE_COVERAGE" => File.join(directory, "regression-coverage") },
      RbConfig.ruby, "-S", "rspec", "-I", "spec", *prediction.fetch(:spec_files), chdir: root)
    expect(status).not_to be_success
    expect(output).to include("regression", "1 example, 1 failure")
  end

  # @spec TEST-SUITE-035
  it "retains a source-inspection guard that raw Ruby coverage cannot select" do
    setup_source
    guard = add_source_inspection_guard
    source = git("rev-parse", "HEAD")
    paths = collect_shards(source)
    evidence = { map_paths: paths, recipe: described_class.recipe(root, source), collection_id: "41:1",
      shard_count: 5, expected_spec_files: described_class.inventory(root, source), max_age_seconds: 600 }
    write("app/shared.rb", "# TenantContext.with_system_access\nmodule SharedProbe; def self.value; 'original'; end; end\n")
    git("add", "--", "app/shared.rb")
    git("commit", "-qm", "injected source-only regression")
    candidate = git("rev-parse", "HEAD")
    prediction = Crystalball::CI::Prediction.call(repository: root, baseline_sha: source, candidate_sha: candidate, evidence: evidence)
    expect(prediction.fetch(:status)).to eq("selected")
    expect(prediction.fetch(:spec_files)).not_to include(guard)
    policy = described_class::Policy.new(JSON.parse(File.read(File.join(root, described_class::POLICY_PATH))))
    selected = (prediction.fetch(:spec_files) + policy.always_run(described_class.inventory(root, candidate))).uniq
    expect(selected).to include(guard)

    output, status = Open3.capture2e({ "PROBE_COVERAGE" => File.join(directory, "source-regression-coverage") },
      RbConfig.ruby, "-S", "rspec", "-I", "spec", *selected, chdir: root)
    expect(status).not_to be_success
    expect(output).to include("source inspection", "1 failure")
  end

  # @spec TEST-SUITE-038
  it "does not collect when the documented kill switch is enabled" do
    source = setup_source
    scope = Paid::RspecShards.select(root: root, count: 5, index: 0)
    report = File.join(directory, "report.json")
    output, status = Open3.capture2e({ "GITHUB_SHA" => source, "PAID_TIA_DISABLED" => "true", "RSPEC_IMPACT_DISABLED" => "0", "RSPEC_IMPACT_COLLECT" => "true",
      "RSPEC_SHARD_INDEX" => "0", "PROBE_COVERAGE" => File.join(directory, "coverage") }, RbConfig.ruby, "-S", "rspec", "-I", "spec",
      "--require", hook, "--format", "json", "--out", report, *scope, chdir: root)

    expect(status).to be_success, output
    expect(File).not_to exist(File.join(root, "tmp/rspec-impact-raw-0.yml"))
  end
end
