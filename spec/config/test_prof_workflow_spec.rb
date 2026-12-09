# frozen_string_literal: true

require "spec_helper"
require "yaml"

# Configuration files have no Ruby class.
# rubocop:disable RSpec/DescribeClass
RSpec.describe "Manual test profiling workflow", :no_db do
  let(:workflow) { YAML.safe_load_file(File.expand_path("../../.github/workflows/test_prof.yml", __dir__)) }
  let(:trigger) { workflow.fetch("on", workflow[true]) }

  # @spec TEST-SUITE-009
  it "allows the known serial suite to finish within a bounded job" do
    expect(workflow.fetch("jobs").fetch("profile").fetch("timeout-minutes")).to be >= 360
  end

  # @spec TEST-SUITE-043
  it "offers paired measurement without removing either factory profiler" do
    options = trigger.fetch("workflow_dispatch").fetch("inputs").fetch("profiler").fetch("options")
    expect(options).to include("factory_prof", "factory_doctor", "impact_pair")
  end

  # @spec TEST-SUITE-043
  it "queues manual profiling without cancelling an existing run" do
    expect(workflow.fetch("concurrency").fetch("cancel-in-progress")).to be(false)
    expect(workflow.fetch("concurrency").fetch("group")).to include("${{ github.run_id }}")
  end

  # @spec TEST-SUITE-043
  it "passes the repository kill switch to the profiling process" do
    expect(workflow.fetch("env")).to include(
      "PAID_TIA_DISABLED" => "${{ vars.PAID_TIA_DISABLED == 'true' && 'true' || 'false' }}"
    )
  end

  # @spec TEST-SUITE-043
  it "runs tests with the restricted database role and system-access RLS baseline" do
    expect(workflow.fetch("jobs").fetch("profile").fetch("env")).to include(
      "DB_USERNAME" => "paid_runtime",
      "PGOPTIONS" => "-c paid.bypass_tenant_rls=true"
    )
  end

  # @spec TEST-SUITE-043
  it "creates and verifies a role that cannot bypass tenant isolation" do
    steps = workflow.fetch("jobs").fetch("profile").fetch("steps")
    role = steps.find { |step| step["name"] == "Create restricted test role" }

    expect(role.fetch("env")).to include("PGPASSWORD" => "postgres")
    expect(role.fetch("run")).to include("NOSUPERUSER NOBYPASSRLS", "-U paid_runtime -d postgres -c 'SELECT 1'")
  end

  # @spec TEST-SUITE-043
  it "installs the normal collector toolchain before profiling" do
    steps = workflow.fetch("jobs").fetch("profile").fetch("steps")
    installation = steps.find { |step| step["name"] == "Install ast-grep" }
    profiling = steps.find { |step| step["name"] == "Run test-prof" }

    expect(installation).not_to be_nil
    expect(installation.fetch("env")).to include("AST_GREP_DOWNLOAD_MAX_TIME" => "60", "DEPENDENCY_SETUP_TIMEOUT" => "90s")
    expect(installation.fetch("run")).to include("bin/retry-with-process-group", "bin/install-ast-grep", '>> "$GITHUB_PATH"')
    expect(steps.index(installation)).to be < steps.index(profiling)
  end

  # @spec TEST-SUITE-045
  it "keeps build scratch outside the collected checkout" do
    job = workflow.fetch("jobs").fetch("profile")
    expect(job.fetch("env")).not_to have_key("TMPDIR")
    preparation = job.fetch("steps").find { |step| step["name"] == "Prepare workspace cache directories" }
    expect(preparation.fetch("run")).to include('export TMPDIR="$RUNNER_TEMP/paid-build-tmp"', '>> "$GITHUB_ENV"')
  end
end

# rubocop:enable RSpec/DescribeClass
