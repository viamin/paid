# frozen_string_literal: true

require "spec_helper"
require "psych"
require "open3"
require "pathname"
require "tempfile"

class StagedCiWorkflow < Pathname
end

RSpec.describe StagedCiWorkflow, :no_db do
  def workflow(name)
    Psych.safe_load_file(File.expand_path("../../.github/workflows/#{name}.yml", __dir__))
  end

  # @spec STAGED-CI-005
  it "triggers deferred validation on readiness and later updates" do
    %w[ci mutation codeql].each do |name|
      expect(workflow(name).fetch(true).fetch("pull_request").fetch("types"))
        .to include("ready_for_review", "synchronize", "converted_to_draft")
      expect(workflow(name).fetch(true).fetch("pull_request")).not_to have_key("paths")
      expect(workflow(name).fetch(true).fetch("pull_request")).not_to have_key("paths-ignore")
    end
  end

  # @spec STAGED-CI-005
  it "does not allocate deferred jobs on drafts and retains main and scheduled coverage" do
    expect(workflow("ci").fetch("jobs").fetch("schemathesis").fetch("if")).to include("draft == false")
    expect(workflow("ci").fetch("jobs").fetch("performance").fetch("if")).to include("draft == false")
    expect(workflow("mutation").fetch("jobs").fetch("incremental").fetch("if")).to include("draft == false")
    codeql = workflow("codeql")
    expect(codeql.fetch("jobs").fetch("analyze").fetch("if")).to include("draft == false")
    expect(codeql.fetch("jobs").fetch("analyze").fetch("strategy").fetch("matrix").fetch("language"))
      .to eq(%w[actions javascript-typescript python ruby])
    expect(codeql.fetch(true).keys).to include("push", "schedule")
    expect(workflow("mutation").fetch("jobs").fetch("full").fetch("if")).to eq("github.event_name == 'schedule'")
  end

  # @spec TEST-SUITE-025
  it "does not allocate bookkeeping or recovery runners after workflow cancellation" do
    %w[shard-status shard-recovery test].each do |name|
      condition = workflow("ci").fetch("jobs").fetch(name).fetch("if")
      expect(condition).to include("always()", "!cancelled()"), "#{name} must release cancelled workflow concurrency"
    end
  end

  # @spec EPHEMERAL-CI-003
  it "cancels obsolete comment reconciliation while retaining ordinary result cleanup" do
    job = workflow("ephemeral_tests").fetch("jobs").fetch("comment-results")
    expect(job.fetch("if")).to include("always()", "!cancelled()")
    expect(job.fetch("needs")).to eq(%w[detect run-tests])
    script = job.fetch("steps").first.fetch("run")
    expect(script).to include('if [ "$HAS_TESTS" != "true" ]; then', "--method DELETE")
  end

  # @spec STAGED-CI-005
  it "requires all selected CI jobs before the ready gate passes" do
    job = workflow("ci").fetch("jobs").fetch("ready-validation")
    script = job.fetch("steps").first.fetch("run")
    %w[success failure cancelled skipped].each do |result|
      env = { "LINT_RESULT" => "success", "PACT_RESULT" => "success", "SCHEMA_RESULT" => result,
              "MIGRATIONS_RESULT" => "success", "PERFORMANCE_RESULT" => "success",
              "CONTRACTS_CHANGED" => "", "MIGRATIONS_CHANGED" => "", "PERFORMANCE_CHANGED" => "" }
      _out, _err, status = Open3.capture3(env, "bash", "-e", "-c", script)
      expect(status.success?).to eq(result == "success")
    end
  end

  # @spec STAGED-CI-005
  it "accepts a skipped specialized job only with explicit unrelated-change evidence" do
    script = workflow("ci").fetch("jobs").fetch("ready-validation").fetch("steps").first.fetch("run")
    env = { "LINT_RESULT" => "success", "PACT_RESULT" => "skipped", "SCHEMA_RESULT" => "skipped",
            "MIGRATIONS_RESULT" => "skipped", "PERFORMANCE_RESULT" => "skipped", "CONTRACTS_CHANGED" => "false",
            "MIGRATIONS_CHANGED" => "false", "PERFORMANCE_CHANGED" => "false" }
    _out, _err, status = Open3.capture3(env, "bash", "-e", "-c", script)
    expect(status).to be_success
  end

  # @spec STAGED-CI-012
  it "requires every selected specialist job before ready validation passes" do
    script = workflow("ci").fetch("jobs").fetch("ready-validation").fetch("steps").first.fetch("run")
    results = { "SCHEMA_RESULT" => "success", "PACT_RESULT" => "success", "MIGRATIONS_RESULT" => "success", "PERFORMANCE_RESULT" => "success" }
    detector = { "CONTRACTS_CHANGED" => "true", "MIGRATIONS_CHANGED" => "true", "PERFORMANCE_CHANGED" => "true" }

    results.each_key do |failed_result|
      env = results.merge(failed_result => "failure", "LINT_RESULT" => "success").merge(detector)
      _out, _err, status = Open3.capture3(env, "bash", "-e", "-c", script)
      expect(status).not_to be_success
    end
  end

  # @spec STAGED-CI-012
  it "rejects skipped specialists when detector evidence is missing" do
    script = workflow("ci").fetch("jobs").fetch("ready-validation").fetch("steps").first.fetch("run")
    env = { "LINT_RESULT" => "success", "SCHEMA_RESULT" => "skipped", "PACT_RESULT" => "skipped",
            "MIGRATIONS_RESULT" => "skipped", "PERFORMANCE_RESULT" => "skipped" }
    _out, _err, status = Open3.capture3(env, "bash", "-e", "-c", script)
    expect(status).not_to be_success
  end

  # @spec TEST-SUITE-054
  it "retains full normal-test, coverage, system, security, and CodeQL coverage" do
    ci = workflow("ci")
    expect(ci.fetch("jobs").fetch("test-shards").fetch("strategy").fetch("matrix").fetch("shard"))
      .to eq("${{ fromJSON(needs.mcp-write-tool-inventory.outputs.shards) }}")
    expect(ci.fetch("jobs").fetch("test").fetch("steps").map { |step| step["run"] }.join("\n")).to include("bin/rspec-coverage")
    expect(workflow("system_tests").fetch(true)).to have_key("pull_request")
    expect(workflow("security").fetch(true)).to have_key("pull_request")
    expect(workflow("codeql").fetch("jobs").fetch("analyze").fetch("strategy").fetch("matrix").fetch("language"))
      .to eq(%w[actions javascript-typescript python ruby])
    expect(ci.fetch("env").fetch("PAID_TIA_SELECTIVE_ENABLED")).to include("PAID_TIA_SELECTIVE_ENABLED")
  end

  # @spec STAGED-CI-005
  it "requires selected mutation and CodeQL analysis to succeed" do
    %w[mutation codeql].each do |name|
      job = workflow(name).fetch("jobs").fetch("ready-validation")
      expect(job.fetch("if")).to include("draft == false", "!cancelled()")
      script = job.fetch("steps").first.fetch("run")
      %w[success failure skipped cancelled].each do |result|
        env = { "RESULT" => result }
        env.merge!("SCOPE_RESULT" => "success", "RELEVANT" => "true") if name == "mutation"
        _out, _err, status = Open3.capture3(env, "bash", "-e", "-c", script)
        expect(status.success?).to eq(result == "success")
      end
    end
  end

  # @spec STAGED-CI-007
  it "keeps the native SDK out of static jobs and in runtime jobs" do
    ci_jobs = workflow("ci").fetch("jobs")
    static_jobs = [ ci_jobs.fetch("lint"), ci_jobs.fetch("fasterer"), ci_jobs.fetch("test"), workflow("security").fetch("jobs").fetch("audit"),
      *workflow("agent-image").fetch("jobs").values ]
    static_jobs.each do |job|
      expect(job.fetch("env").fetch("BUNDLE_WITHOUT")).to eq("temporal")
      expect(job.fetch("steps").map { |step| step["run"] }.join("\n"))
        .not_to match(%r{^\s*(?:\./)?bin/install-temporal-build-tools(?:\s|$)})
    end
    %w[mcp-write-tool-inventory test-shards migrations pact-provider-verification].each do |name|
      expect(ci_jobs.fetch(name).fetch("env", {}).fetch("BUNDLE_WITHOUT", "")).not_to include("temporal")
    end
  end

  # @spec STAGED-CI-007
  it "can load static analyzers with the SDK excluded from Bundler" do
    script = 'abort "native SDK installed in static bundle" if Gem.loaded_specs.key?("temporalio"); require "rubocop"; require "brakeman"'
    output, error, status = Open3.capture3({ "BUNDLE_WITHOUT" => "temporal" }, "bundle", "exec", "ruby", "-e", script)
    expect(status.success?).to be(true), "#{output}#{error}"
  end

  # @spec STAGED-CI-007
  it "preserves runner install contracts without the native control-plane SDK" do
    command = [ "bundle", "exec", "ruby", "scripts/extract-runner-install-contract.rb", "opencode" ]
    full, full_error, full_status = Open3.capture3(*command)
    static, static_error, static_status = Open3.capture3({ "BUNDLE_WITHOUT" => "temporal" }, *command)
    expect(full_status.success?).to be(true), full_error
    expect(static_status.success?).to be(true), static_error
    expect(static).to eq(full)
    expect(static).to include("INSTALL_COMMAND=", "PACKAGE=")
  end

  # @spec STAGED-CI-008
  it "rehearses CodeQL before switching uploads and fails closed on invalid mode" do
    steps = workflow("codeql").fetch("jobs").fetch("analyze").fetch("steps")
    upload_mode = steps.find { |step| step["name"] == "Select CodeQL result upload mode" }
    expect(upload_mode).not_to be_nil
    expect(upload_mode.fetch("env").fetch("REHEARSAL")).to eq("${{ vars.PAID_CODEQL_REHEARSAL }}")
    analyze = steps.find { |step| step["name"] == "Analyze code" }
    expect(analyze.fetch("with").fetch("upload")).to eq("${{ steps.upload_mode.outputs.upload }}")
    Tempfile.create("codeql-upload-mode") do |output_file|
      { "true" => "never", "false" => "always", "" => "always", "unexpected" => nil }.each do |mode, upload|
        File.write(output_file.path, "")
        env = { "REHEARSAL" => mode, "GITHUB_OUTPUT" => output_file.path, "GITHUB_STEP_SUMMARY" => File::NULL }
        _out, _error, status = Open3.capture3(env, "bash", "-e", "-o", "pipefail", "-c", upload_mode.fetch("run"))
        expect(status.success?).to eq(!upload.nil?)
        expect(File.read(output_file.path)).to eq(upload ? "upload=#{upload}\n" : "")
      end
    end
  end

  # @spec STAGED-CI-009
  it "cancels on conversion to draft without starting a replacement core suite" do
    jobs = workflow("ci").fetch("jobs")
    expect(workflow("ci").fetch("concurrency").fetch("cancel-in-progress")).to include("pull_request")
    %w[lint mcp-write-tool-inventory test-shards pact-provider-verification migrations fasterer].each do |name|
      expect(jobs.fetch(name).fetch("if").strip).to end_with("&& github.event.action != 'converted_to_draft'")
    end
    expect(jobs.fetch("test").fetch("if")).to include("needs.mcp-write-tool-inventory.result != 'skipped'")
  end

  # CodeQL aborts analysis when the steps of one workflow run different
  # releases, so a dependency update that moves a single step breaks every
  # language job and the ready gate behind it.
  #
  # @spec STAGED-CI-013
  it "pins every CodeQL action step to one release and groups their updates" do
    steps = workflow("codeql").fetch("jobs").values.flat_map { |job| job.fetch("steps", []) }
    pins = steps.filter_map { |step| step["uses"] }.grep(%r{\Agithub/codeql-action/}).map { |uses| uses.split("@").last }
    expect(pins).not_to be_empty
    expect(pins.uniq.size).to eq(1)

    dependabot = Psych.safe_load_file(File.expand_path("../../.github/dependabot.yml", __dir__))
    actions = dependabot.fetch("updates").find { |update| update["package-ecosystem"] == "github-actions" }
    patterns = actions.fetch("groups").values.flat_map { |group| group.fetch("patterns") }
    expect(patterns).to include("github/codeql-action/*")
  end
end
