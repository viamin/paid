# frozen_string_literal: true

require "spec_helper"
require "psych"
require "pathname"
require "json"
require "open3"
require "tmpdir"
require "fileutils"

class RspecImpactWorkflow < Pathname; end

RSpec.describe RspecImpactWorkflow do
  let(:root) { File.expand_path("../..", __dir__) }
  let(:ci) { Psych.safe_load_file(File.join(root, ".github/workflows/ci.yml"), aliases: true) }
  let(:publisher) { Psych.safe_load_file(File.join(root, ".github/workflows/test-impact-baseline.yml"), aliases: true) }

  # @spec TEST-SUITE-042 TEST-SUITE-036
  it "plans once in the existing preflight and keeps full fallback authoritative" do
    job = ci.fetch("jobs").fetch("test-shards")
    steps = job.fetch("steps")
    preflight = ci.fetch("jobs").fetch("mcp-write-tool-inventory")
    plan = preflight.fetch("steps").find { |step| step["name"] == "Plan test impact" }
    tests = steps.find { |step| step["name"] == "Run tests" }
    expect(plan.fetch("run")).to include("if ! bin/retry-with-process-group", "RSPEC_IMPACT_DISABLED=1 bin/rspec-impact plan")
    expect(job.fetch("needs")).to include("mcp-write-tool-inventory")
    expect(tests.fetch("run")).to include("bin/rspec-shard", "--format json")
    expect(tests).not_to have_key("continue-on-error")
    expect(tests.fetch("run")).not_to include("rspec-impact", "selected")
    expect(job.fetch("env").fetch("RSPEC_IMPACT_COLLECT")).to eq("${{ needs.mcp-write-tool-inventory.outputs.collection_enabled }}")
    expect(ci.fetch("jobs").keys.grep(/impact/)).to be_empty
  end

  # @spec TEST-SUITE-042 TEST-SUITE-036
  it "retains recovery shard identity and removes the API token from test processes" do
    recovery = ci.fetch("jobs").fetch("shard-recovery")
    run = recovery.fetch("steps").find { |step| step["name"] == "Run recovered shards" }.fetch("run")
    expect(run).to include('if [ "$index" = "0" ]', "env -u GH_TOKEN bin/rspec-shard", "bin/rspec-impact export")
    5.times do |index|
      upload = recovery.fetch("steps").find { |step| step["name"] == "Upload recovered shard #{index} report" }
      expect(upload.dig("with", "path")).to include("tmp/recovered/rspec-shard-#{index}/tmp/rspec-impact-*.json")
    end
    gate = ci.fetch("jobs").fetch("test")
    expect(gate.fetch("steps").find { |step| step["name"] == "Check combined coverage" }.fetch("run"))
      .to include('bin/rspec-coverage "${reports[@]}"')
  end

  [ "Check combined coverage", "Report selected coverage" ].each do |step_name|
    [ "coverage/.resultset.json", "rspec-shard-0/coverage/.resultset.json" ].each do |report_path|
      # @spec TEST-SUITE-004 TEST-SUITE-048
      it "discovers #{report_path} when running #{step_name}" do
        run = ci.fetch("jobs").fetch("test").fetch("steps")
          .find { |step| step["name"] == step_name }.fetch("run")
        Dir.mktmpdir("workflow-coverage-") do |directory|
          FileUtils.mkdir_p(File.join(directory, "bin"))
          command = File.join(directory, "bin/rspec-coverage")
          File.write(command, "#!/usr/bin/env ruby\nrequire 'json'\nputs JSON.generate(ARGV)\n")
          File.chmod(0o755, command)
          report = File.join("tmp/rspec-shards", report_path)
          FileUtils.mkdir_p(File.dirname(File.join(directory, report)))
          File.write(File.join(directory, report), "{}")
          stdout, stderr, status = Open3.capture3("bash", "-e", "-c", run, chdir: directory)
          expect(status.success?).to be(true), stderr
          expect(JSON.parse(stdout)).to eq([ report ])
        end
      end
    end
  end

  # @spec TEST-SUITE-032 TEST-SUITE-033
  it "evaluates post-completion main proof using trusted code and read-only repository permissions" do
    trigger = publisher["on"] || publisher[true]
    expect(trigger.fetch("workflow_run")).to include("types" => [ "completed" ], "branches" => [ "main" ])
    policy = JSON.parse(File.read(File.join(root, ".github/test-impact-policy.json")))
    names = policy.fetch("required_workflows").keys.map { |path| Psych.safe_load_file(File.join(root, path), aliases: true).fetch("name") }
    expect(trigger.dig("workflow_run", "workflows")).to match_array(names)
    expect(publisher.fetch("permissions")).to eq("contents" => "read", "actions" => "read")
    job = publisher.fetch("jobs").fetch("publish")
    expect(job.fetch("if")).to include("head_repository.full_name == github.repository", "workflow_run.event == 'push'")
    checkout = job.fetch("steps").first.fetch("with")
    expect(checkout).to include("ref" => "${{ github.sha }}", "persist-credentials" => false)
    expect(checkout.fetch("ref")).not_to include("workflow_run")
    upload = job.fetch("steps").find { |step| step["name"] == "Publish verified baseline" }
    expect(upload.fetch("if")).to eq("steps.verify.outputs.published == 'true'")
    expect(upload.dig("with", "retention-days")).to eq(7)
  end

  # @spec TEST-SUITE-032
  it "keeps artifact evaluation independent of native worker installation" do
    environment = publisher.fetch("jobs").fetch("publish").fetch("env", {})

    expect(environment).to include("BUNDLE_FROZEN" => "true", "BUNDLE_WITHOUT" => "temporal")
    %w[test-shards shard-recovery].each do |name|
      expect(ci.dig("jobs", name, "env", "BUNDLE_WITHOUT").to_s.split).not_to include("temporal")
    end
  end

  # @spec TEST-SUITE-038
  it "requires opt-in and honors the kill switch for manual and automatic baseline publication" do
    condition = publisher.fetch("jobs").fetch("publish").fetch("if")
    script = <<~JS
      const [condition, vars, github] = process.argv.slice(1);
      const evaluate = new Function("vars", "github", `return (${condition})`);
      process.stdout.write(String(evaluate(JSON.parse(vars), JSON.parse(github))));
    JS
    [ "workflow_dispatch", "workflow_run" ].each do |event|
      github = { event_name: event, repository: "viamin/paid",
        event: { workflow_run: { event: "push", head_sha: "a" * 40, head_repository: { full_name: "viamin/paid" } } } }
      [ [ {}, false ], [ { PAID_TIA_SHADOW_ENABLED: "true" }, true ],
       [ { PAID_TIA_SHADOW_ENABLED: "true", PAID_TIA_DISABLED: "true" }, false ],
       [ { PAID_TIA_BOOTSTRAP_SHA: "a" * 40 }, event == "workflow_run" ],
       [ { PAID_TIA_BOOTSTRAP_SHA: "b" * 40 }, false ],
       [ { PAID_TIA_BOOTSTRAP_SHA: "a" * 40, PAID_TIA_DISABLED: "true" }, false ] ].each do |vars, expected|
        vars = { PAID_TIA_DISABLED: "", PAID_TIA_SHADOW_ENABLED: "", PAID_TIA_BOOTSTRAP_SHA: "" }.merge(vars)
        output, error, status = Open3.capture3("node", "-e", script, condition, JSON.generate(vars), JSON.generate(github))
        expect(status.success?).to be(true), error
        expect(output).to eq(expected.to_s), "#{event} with #{vars} must require both rollout guards"
      end
    end
  end

  # @spec TEST-SUITE-037 TEST-SUITE-038
  it "keeps a truthful diagnostic report and an owner kill switch without relaxing the full test gate" do
    job = ci.fetch("jobs").fetch("test")
    report = job.fetch("steps").find { |step| step["name"] == "Compare test impact shadow with full results" }
    expect(report).to include("if" => "always() && !cancelled() && needs.mcp-write-tool-inventory.outputs.impact_scope == 'full'", "continue-on-error" => true)
    expect(job.fetch("steps").first.fetch("run")).to include("exit 1")
    %w[test-shards shard-recovery].each do |name|
      expect(ci.fetch("jobs").fetch(name).fetch("env").fetch("RSPEC_IMPACT_DISABLED")).to eq("${{ needs.mcp-write-tool-inventory.outputs.impact_disabled }}")
    end
  end
end
