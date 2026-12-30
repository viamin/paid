# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "digest"
require "open3"
require "rbconfig"
require_relative "../../scripts/lib/rspec_impact"

RSpec.describe Paid::RspecImpact, :no_db do
  let(:root) { Dir.mktmpdir("selected-shard") }
  let(:scope) { %w[spec/a_spec.rb spec/b_spec.rb] }
  let(:context) do
    { "event_name" => "pull_request", "candidate_sha" => git("rev-parse", "HEAD"),
      "pr_head_sha" => git("rev-parse", "HEAD^2"), "base_sha" => git("rev-parse", "HEAD^1"), "policy_sha" => git("rev-parse", "HEAD^1"), "base_ref" => "main",
      "run_id" => "51", "attempt" => "1", "pr_number" => "2" }
  end
  let(:plan) do
    { "status" => "selected", "execution_scope" => "selected", "full_verification_required" => false,
      "rollout_blockers" => [], "context" => context, "scope" => scope, "spec_files" => [ scope.first ] }
  end

  around do |example|
    prepare_checkout
    example.run
  ensure
    FileUtils.remove_entry(root)
  end

  def git(*arguments)
    output, error, status = Open3.capture3("git", "-C", root, *arguments)
    raise error unless status.success?

    output.strip
  end

  def write(path, content)
    target = File.join(root, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, content)
  end

  def prepare_checkout
    source = File.expand_path("../..", __dir__)
    %w[bin/rspec-shard scripts/lib/rspec_shards.rb scripts/lib/rspec_impact.rb
      scripts/lib/rspec_impact/execution.rb scripts/lib/rspec_impact/verification.rb scripts/lib/rspec_impact/execution_hook.rb].each do |path|
      write(path, File.read(File.join(source, path)))
    end
    write("bin/rspec-impact", File.read(File.join(source, "bin/rspec-impact")))
    Dir.glob("scripts/lib/rspec_impact/**/*", base: source).each do |path|
      write(path, File.read(File.join(source, path))) if File.file?(File.join(source, path))
    end
    scope.each { |path| write(path, "RSpec.describe(#{path.inspect}) { it('runs') { expect(true).to be(true) } }\n") }
    write("bin/rspec", "require 'json'; require 'rspec/core'\nFile.write(ENV.fetch('ARGV_RECEIPT'), JSON.generate(ARGV))\nexit RSpec::Core::Runner.run(ARGV)\n")
    git("init", "-qb", "main")
    git("config", "user.name", "Shard fixture")
    git("config", "user.email", "fixture@example.invalid")
    git("config", "commit.gpgsign", "false")
    git("add", "--", "bin", "scripts", "spec")
    git("commit", "-qm", "runner fixture")
    git("checkout", "-qb", "candidate")
    git("commit", "--allow-empty", "-qm", "candidate fixture")
    git("checkout", "-q", "main")
    git("merge", "--no-ff", "-qm", "tested merge fixture", "candidate")
  end

  def run_shard(value = plan, arguments: [ "--list" ], overrides: {}, count: 1, index: 0)
    bytes = JSON.generate(value)
    path = File.join(root, "tmp/plan.json")
    write("tmp/plan.json", bytes)
    env = { "RSPEC_SHARD_COUNT" => count.to_s, "RSPEC_SHARD_INDEX" => index.to_s, "PAID_TIA_SELECTIVE_ENABLED" => "true",
      "PAID_TIA_DISABLED" => nil, "RSPEC_IMPACT_DISABLED" => nil, "RSPEC_IMPACT_COLLECT" => nil, "RSPEC_IMPACT_RECORD_EXECUTION" => nil,
      "RSPEC_IMPACT_EXECUTION_RECEIPT" => nil, "RSPEC_IMPACT_EXECUTION_ROOT" => nil,
      "RSPEC_IMPACT_PLAN" => path, "RSPEC_IMPACT_PLAN_SHA256" => Digest::SHA256.hexdigest(bytes),
      "GITHUB_EVENT_NAME" => context.fetch("event_name"), "GITHUB_SHA" => context.fetch("candidate_sha"),
      "PR_HEAD_SHA" => context.fetch("pr_head_sha"), "PR_BASE_SHA" => context.fetch("base_sha"),
      "PR_BASE_REF" => context.fetch("base_ref"),
      "PR_NUMBER" => context.fetch("pr_number"), "GITHUB_RUN_ID" => context.fetch("run_id"),
      "GITHUB_RUN_ATTEMPT" => context.fetch("attempt"), "ARGV_RECEIPT" => File.join(root, "tmp/argv.json") }
    output, error, status = Open3.capture3(env.merge(overrides), RbConfig.ruby, File.join(root, "bin/rspec-shard"), *arguments, chdir: root)
    expect(status.success?).to be(true), [ error, output ].join("\n")
    output.lines.map(&:chomp)
  end

  # @spec TEST-SUITE-048 TEST-SUITE-049
  it "exports a full fallback and the exact plan digest when prediction is unavailable" do
    destination = File.join(root, "tmp/unavailable-plan.json")
    output_path = File.join(root, "tmp/outputs")
    env = { "GITHUB_REPOSITORY" => nil, "GH_TOKEN" => nil, "GITHUB_OUTPUT" => output_path,
      "GITHUB_EVENT_NAME" => "push", "GITHUB_REF" => "refs/heads/main", "GITHUB_SHA" => context.fetch("candidate_sha"),
      "PAID_TIA_BOOTSTRAP_SHA" => context.fetch("candidate_sha"), "PAID_TIA_SHADOW_ENABLED" => nil,
      "PAID_TIA_DISABLED" => nil, "RSPEC_IMPACT_DISABLED" => nil }
    _output, error, status = Open3.capture3(env, RbConfig.ruby, File.join(root, "bin/rspec-impact"), "plan", destination, chdir: root)
    expect(status.success?).to be(true), error
    expect(File.read(output_path).lines.map(&:chomp)).to include("impact_scope=full",
      "plan_sha256=#{Digest::SHA256.file(destination).hexdigest}", "collection_enabled=true", "impact_disabled=0")
  end

  # @spec TEST-SUITE-047
  it "lists the selected files rather than the complete partition" do
    expect(run_shard).to eq([ scope.first ])
  end

  # @spec TEST-SUITE-047 MAIN-CI-009
  it "uses the tested merge parent when the PR event base SHA is historical" do
    expect(run_shard(overrides: { "PR_BASE_SHA" => "f" * 40 })).to eq([ scope.first ])
  end

  # @spec TEST-SUITE-047
  it "preserves a valid empty list" do
    expect(run_shard(plan.merge("spec_files" => []))).to eq([])
  end

  # @spec TEST-SUITE-047
  it "falls back to the full partition when the distributed digest is wrong" do
    expect(run_shard(overrides: { "RSPEC_IMPACT_PLAN_SHA256" => "0" * 64 })).to eq(scope)
  end

  # @spec TEST-SUITE-047
  it "falls back when the checked-out revision differs from the planned revision" do
    expect(run_shard(overrides: { "GITHUB_SHA" => "f" * 40 })).to eq(scope)
  end

  # @spec TEST-SUITE-047 TEST-SUITE-048
  it "runs normal RSpec with only selected file arguments and records its outcome" do
    run_shard(arguments: [ "--format", "json", "--out", "tmp/report.json" ])

    expect(JSON.parse(File.read(File.join(root, "tmp/report.json"))).dig("summary", "example_count")).to eq(1)
    expect(JSON.parse(File.read(File.join(root, "tmp/rspec-impact-execution-0.json"))))
      .to include("scope" => "selected", "spec_files" => [ scope.first ], "status" => "reported", "executed_spec_files" => [ scope.first ])
    expect(JSON.parse(File.read(File.join(root, "tmp/rspec-impact-execution-0.json")))["report_sha256"])
      .to eq(Digest::SHA256.file(File.join(root, "tmp/report.json")).hexdigest)
  end

  # @spec TEST-SUITE-047 TEST-SUITE-048
  it "records an empty partition without invoking RSpec" do
    run_shard(plan.merge("spec_files" => []), arguments: [ "--format", "json", "--out", "tmp/report.json" ])

    expect(File.exist?(File.join(root, "tmp/argv.json"))).to be(false)
    expect(File.exist?(File.join(root, "tmp/report.json"))).to be(false)
    expect(JSON.parse(File.read(File.join(root, "tmp/rspec-impact-execution-0.json"))))
      .to include("scope" => "selected", "spec_files" => [], "status" => "empty", "exit_status" => 0)
  end

  # @spec TEST-SUITE-047
  it "preserves ordinary local RSpec filters without requiring an execution receipt" do
    write("spec/fixture_helper.rb", "RSpec.configure { |config| config.example_status_persistence_file_path = 'tmp/status.txt' }\n")
    write("tmp/status.txt", "example_id | status | run_time |\n--- | --- | --- |\n./spec/a_spec.rb[1:1] | failed | 0 seconds |\n./spec/b_spec.rb[1:1] | passed | 0 seconds |\n")
    run_shard(arguments: [ "--require", "./spec/fixture_helper.rb", "--only-failures", "--format", "json", "--out", "tmp/report.json" ],
      overrides: { "RSPEC_IMPACT_PLAN" => nil, "PAID_TIA_SELECTIVE_ENABLED" => nil, "RSPEC_IMPACT_RECORD_EXECUTION" => nil })

    expect(JSON.parse(File.read(File.join(root, "tmp/report.json"))).dig("summary", "example_count")).to eq(1)
    expect(File.exist?(File.join(root, "tmp/rspec-impact-execution-0.json"))).to be(false)
  end

  # @spec TEST-SUITE-048
  it "records full execution when CI explicitly requests a receipt" do
    run_shard(arguments: [ "--format", "json", "--out", "tmp/report.json" ],
      overrides: { "RSPEC_IMPACT_PLAN" => nil, "PAID_TIA_SELECTIVE_ENABLED" => nil, "RSPEC_IMPACT_RECORD_EXECUTION" => "true" })

    expect(JSON.parse(File.read(File.join(root, "tmp/report.json"))).dig("summary", "example_count")).to eq(2)
    expect(JSON.parse(File.read(File.join(root, "tmp/rspec-impact-execution-0.json"))))
      .to include("scope" => "full", "status" => "reported", "executed_spec_files" => scope)
  end

  def run_verifier(overrides = {})
    env = { "GITHUB_EVENT_NAME" => context.fetch("event_name"), "GITHUB_SHA" => context.fetch("candidate_sha"),
      "GITHUB_RUN_ID" => context.fetch("run_id"), "GITHUB_RUN_ATTEMPT" => context.fetch("attempt"),
      "PR_HEAD_SHA" => context.fetch("pr_head_sha"), "PR_BASE_SHA" => context.fetch("base_sha"),
      "PR_BASE_REF" => context.fetch("base_ref"), "PR_NUMBER" => context.fetch("pr_number"),
      "RSPEC_IMPACT_EXPECTED_SCOPE" => "full", "RSPEC_IMPACT_PROCESS_SUCCESS" => "true",
      "RSPEC_SHARD_COUNT" => "5",
      "PAID_TIA_SELECTIVE_ENABLED" => nil, "RSPEC_IMPACT_PLAN" => nil,
      "PAID_TIA_DISABLED" => nil, "RSPEC_IMPACT_DISABLED" => nil, "RSPEC_IMPACT_PLAN_SHA256" => nil,
      "GH_TOKEN" => nil, "GITHUB_REPOSITORY" => nil, "GITHUB_OUTPUT" => File.join(root, "tmp/outputs") }
    Open3.capture3(env.merge(overrides), RbConfig.ruby, File.join(root, "bin/rspec-impact"), "verify-execution", "tmp/verified.json", chdir: root)
  end

  # @spec TEST-SUITE-048
  it "fails the verification command when execution evidence is absent" do
    _output, _error, status = run_verifier

    expect(status.success?).to be(false)
  end

  # @spec TEST-SUITE-059
  it "records unavailable telemetry without changing test verification authority" do
    _output, _error, status = Open3.capture3({ "GH_TOKEN" => nil, "GITHUB_REPOSITORY" => nil },
      RbConfig.ruby, File.join(root, "bin/rspec-impact"), "metrics", "tmp/metrics.json", chdir: root)

    expect(status.success?).to be(true)
    expect(JSON.parse(File.read(File.join(root, "tmp/metrics.json"))))
      .to include("status" => "unavailable", "reason" => "timings_unavailable")
  end

  context "with five shard results" do
    let(:scope) { %w[a b c d e].map { |name| "spec/#{name}_spec.rb" } }

    def run_shards(selected: false, count: 5)
      count.times do |index|
        directory = "tmp/rspec-shards/rspec-shard-#{index}/tmp"
        FileUtils.mkdir_p(File.join(root, directory))
        run_shard(count:, index:, arguments: [ "--format", "json", "--out", "#{directory}/rspec-shard-#{index}.json" ],
          overrides: selected ? {} : { "RSPEC_IMPACT_PLAN" => nil, "PAID_TIA_SELECTIVE_ENABLED" => nil, "RSPEC_IMPACT_RECORD_EXECUTION" => "true" })
        FileUtils.cp(File.join(root, "tmp/rspec-impact-execution-#{index}.json"), File.join(root, directory))
      end
    end

    def verification_api_fixture(default_branch_sha: context.fetch("base_sha"))
      prefix = "https://api.github.com/repos/fixture/repo"
      responses = { prefix => { "default_branch" => "main" },
        "#{prefix}/commits/main" => { "sha" => default_branch_sha },
        "#{prefix}/pulls/2" => { "head" => { "sha" => context.fetch("pr_head_sha") }, "base" => { "sha" => "f" * 40, "ref" => "main" } } }
      write("tmp/github_fixture.rb", <<~RUBY)
        require "bundler/setup"
        require "webmock"
        require "json"
        include WebMock::API
        WebMock.enable!
        JSON.parse(#{JSON.generate(responses).inspect}).each do |url, body|
          stub_request(:get, url).to_return(body: JSON.generate(body), headers: { "Content-Type" => "application/json" })
        end
      RUBY
    end

    # @spec TEST-SUITE-047 TEST-SUITE-048
    it "verifies actual selected processes and explicit empty receipts against the current tested base" do
      run_shards(selected: true)
      verification_api_fixture
      output, error, status = run_verifier("RSPEC_IMPACT_EXPECTED_SCOPE" => "selected", "PAID_TIA_SELECTIVE_ENABLED" => "true",
        "RSPEC_IMPACT_PLAN" => File.join(root, "tmp/plan.json"), "RSPEC_IMPACT_PLAN_SHA256" => Digest::SHA256.file(File.join(root, "tmp/plan.json")).hexdigest,
        "GH_TOKEN" => "fixture-token", "GITHUB_REPOSITORY" => "fixture/repo", "RUBYOPT" => "-r#{File.join(root, 'tmp/github_fixture.rb')}")
      expect(status.success?).to be(true), [ error, output ].join("\n")
      expect(JSON.parse(File.read(File.join(root, "tmp/verified.json")))).to include("scope" => "selected", "example_count" => 1, "full_rspec_execution_complete" => false)
    end

    # @spec TEST-SUITE-047 TEST-SUITE-048
    it "verifies the selected execution when the default branch advanced after the tested merge" do
      run_shards(selected: true)
      verification_api_fixture(default_branch_sha: "a" * 40)
      output, error, status = run_verifier("RSPEC_IMPACT_EXPECTED_SCOPE" => "selected", "PAID_TIA_SELECTIVE_ENABLED" => "true",
        "RSPEC_IMPACT_PLAN" => File.join(root, "tmp/plan.json"), "RSPEC_IMPACT_PLAN_SHA256" => Digest::SHA256.file(File.join(root, "tmp/plan.json")).hexdigest,
        "GH_TOKEN" => "fixture-token", "GITHUB_REPOSITORY" => "fixture/repo", "RUBYOPT" => "-r#{File.join(root, 'tmp/github_fixture.rb')}")
      expect(status.success?).to be(true), [ error, output ].join("\n")
      expect(JSON.parse(File.read(File.join(root, "tmp/verified.json")))).to include("scope" => "selected", "example_count" => 1)
    end

    # @spec TEST-SUITE-048
    it "verifies finalized reports from five actual RSpec processes" do
      run_shards
      output, error, status = run_verifier

      expect(status.success?).to be(true), [ error, output ].join("\n")
      expect(JSON.parse(File.read(File.join(root, "tmp/verified.json"))))
        .to include("scope" => "full", "example_count" => 5, "full_rspec_execution_complete" => true)
    end

    # @spec TEST-SUITE-058
    it "verifies one and two actual selected processes without expecting nonexistent shards" do
      verification_api_fixture
      [ 1, 2 ].each do |count|
        run_shards(selected: true, count:)
        output, error, status = run_verifier("RSPEC_SHARD_COUNT" => count.to_s,
          "RSPEC_IMPACT_EXPECTED_SCOPE" => "selected", "PAID_TIA_SELECTIVE_ENABLED" => "true",
          "RSPEC_IMPACT_PLAN" => File.join(root, "tmp/plan.json"), "RSPEC_IMPACT_PLAN_SHA256" => Digest::SHA256.file(File.join(root, "tmp/plan.json")).hexdigest,
          "GH_TOKEN" => "fixture-token", "GITHUB_REPOSITORY" => "fixture/repo", "RUBYOPT" => "-r#{File.join(root, 'tmp/github_fixture.rb')}")
        expect(status.success?).to be(true), [ error, output ].join("\n")
        expect(JSON.parse(File.read(File.join(root, "tmp/verified.json"))))
          .to include("shard_count" => count, "scope" => "selected", "example_count" => 1)
      end
    end
  end
end
