# frozen_string_literal: true

require "spec_helper"
require "psych"
require "open3"
require "pathname"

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

  # @spec STAGED-CI-005
  it "requires all selected CI jobs before the ready gate passes" do
    job = workflow("ci").fetch("jobs").fetch("ready-validation")
    script = job.fetch("steps").first.fetch("run")
    %w[success failure cancelled skipped].each do |result|
      env = { "LINT_RESULT" => "success", "SCHEMA_RESULT" => result, "PERFORMANCE_RESULT" => "success",
              "CONTRACTS_CHANGED" => "", "PERFORMANCE_CHANGED" => "" }
      _out, _err, status = Open3.capture3(env, "bash", "-e", "-c", script)
      expect(status.success?).to eq(result == "success")
    end
  end

  # @spec STAGED-CI-005
  it "accepts a skipped specialized job only with explicit unrelated-change evidence" do
    script = workflow("ci").fetch("jobs").fetch("ready-validation").fetch("steps").first.fetch("run")
    env = { "LINT_RESULT" => "success", "SCHEMA_RESULT" => "skipped", "PERFORMANCE_RESULT" => "skipped",
            "CONTRACTS_CHANGED" => "false", "PERFORMANCE_CHANGED" => "false" }
    _out, _err, status = Open3.capture3(env, "bash", "-e", "-c", script)
    expect(status).to be_success
  end

  # @spec STAGED-CI-005
  it "never treats skipped mutation or CodeQL analysis as success" do
    %w[mutation codeql].each do |name|
      job = workflow(name).fetch("jobs").fetch("ready-validation")
      expect(job.fetch("if")).to include("draft == false", "!cancelled()")
      script = job.fetch("steps").first.fetch("run")
      %w[success failure skipped cancelled].each do |result|
        _out, _err, status = Open3.capture3({ "RESULT" => result }, "bash", "-e", "-c", script)
        expect(status.success?).to eq(result == "success")
      end
    end
  end

  # @spec STAGED-CI-007
  it "keeps the native SDK out of static jobs and in runtime jobs" do
    ci_jobs = workflow("ci").fetch("jobs")
    static_jobs = [ ci_jobs.fetch("lint"), ci_jobs.fetch("fasterer"), workflow("security").fetch("jobs").fetch("audit") ]
    static_jobs.each do |job|
      expect(job.fetch("env").fetch("BUNDLE_WITHOUT")).to eq("temporal")
      expect(job.fetch("steps").none? { |step| step["run"].to_s.include?("bin/install-temporal-build-tools") }).to be(true)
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
end
