# frozen_string_literal: true

require "spec_helper"
require "pathname"
require "psych"
require "tmpdir"
require "fileutils"
require "open3"

class TestEnvironmentWorkflowsFile < Pathname
end

RSpec.describe TestEnvironmentWorkflowsFile, :no_db do
  let(:repository_root) { Pathname.new(File.expand_path("../..", __dir__)) }
  let(:workflow_paths) do
    %w[
      .github/workflows/ci.yml
      .github/workflows/pr-screenshots.yml
      .github/workflows/pr-screenshots-publish.yml
      .github/workflows/system_tests.yml
      .github/workflows/test_prof.yml
      .github/workflows/ephemeral_tests.yml
    ]
  end

  let(:native_tool_workflow_paths) { workflow_paths + [ ".github/workflows/mutation.yml" ] }

  def workflow_config(path)
    Psych.safe_load_file(repository_root.join(path), aliases: true)
  end

  def test_env_blocks_for(path)
    workflow = workflow_config(path)

    workflow.fetch("jobs").flat_map do |_name, job|
      blocks = []
      blocks << job.fetch("env") if job["env"].is_a?(Hash) && job.dig("env", "RAILS_ENV") == "test"

      blocks.concat(
        Array(job["steps"]).filter_map do |step|
          next unless step["env"].is_a?(Hash) && step.dig("env", "RAILS_ENV") == "test"

          step.fetch("env")
        end
      )

      blocks
    end
  end

  def normalize_steps_for(path)
    workflow = workflow_config(path)

    workflow.fetch("jobs").flat_map do |_name, job|
      Array(job["steps"]).select { |step| step["name"] == "Normalize test master key" }
    end
  end

  def fallback_key_export?(run_script)
    legacy_export = 'echo "RAILS_TEST_KEY=$RAILS_MASTER_KEY_FALLBACK" >> "$GITHUB_ENV"'
    multiline_export_fragments = [
      'echo "RAILS_TEST_KEY<<${delimiter}"',
      "printf '%s\\n' \"$RAILS_MASTER_KEY_FALLBACK\"",
      'echo "${delimiter}"',
      '} >> "$GITHUB_ENV"'
    ]

    run_script.include?(legacy_export) || multiline_export_fragments.all? { |fragment| run_script.include?(fragment) }
  end

  def prepare_workspace_cache_steps_for(path)
    workflow = workflow_config(path)

    workflow.fetch("jobs").filter_map do |_name, job|
      next unless job["env"].is_a?(Hash) && job.dig("env", "RAILS_ENV") == "test"

      steps = Array(job["steps"])
      prepare_index = steps.index { |step| step["name"] == "Prepare workspace cache directories" }
      ruby_index = steps.index { |step| step["name"] == "Set up Ruby" }
      node_index = steps.index { |step| step["name"] == "Set up Node" }
      next if prepare_index.nil? || ruby_index.nil? || node_index.nil?

      {
        step: steps.fetch(prepare_index),
        env: job.fetch("env"),
        prepare_index:,
        ruby_index:,
        node_index:
      }
    end
  end

  def expected_libpq_credentials
    {
      ".github/workflows/ci.yml" => [ "postgres", "postgres" ],
      ".github/workflows/pr-screenshots-publish.yml" => [ "postgres", "postgres" ],
      ".github/workflows/system_tests.yml" => [ "paid", "paid" ],
      ".github/workflows/test_prof.yml" => [ "paid_runtime", "paid_runtime" ],
      ".github/workflows/ephemeral_tests.yml" => [ "postgres", "postgres" ]
    }
  end

  def expected_cache_preparation(env)
    commands = [ 'mkdir -p "$TMPDIR" "$YARN_CACHE_FOLDER" "$XDG_CACHE_HOME" "$npm_config_cache" "$PLAYWRIGHT_BROWSERS_PATH"' ]
    unless env.key?("TMPDIR")
      commands.unshift('export TMPDIR="$RUNNER_TEMP/paid-build-tmp"', 'echo "TMPDIR=$TMPDIR" >> "$GITHUB_ENV"')
    end
    commands
  end

  def libpq_environment_blocks_for(path)
    blocks = test_env_blocks_for(path)
    return blocks unless path == ".github/workflows/ci.yml"

    # Application and benchmark code exercise the restricted paid_runtime role;
    # every other test-mode job uses the postgres bootstrap credentials.
    restricted_jobs = [ "test-shards", "shard-recovery", "performance" ]
    restricted_envs = restricted_jobs.filter_map do |job_name|
      workflow_config(path).fetch("jobs")[job_name]&.fetch("env", nil)
    end
    blocks.reject { |env| restricted_envs.include?(env) }
  end

  it "sets an explicit test secret key base anywhere Rails boots in test mode" do
    workflow_paths.each do |path|
      expect(test_env_blocks_for(path)).to all(include("SECRET_KEY_BASE" => "test-secret-key-base")),
        "expected #{path} test env blocks to set SECRET_KEY_BASE explicitly"
    end
  end

  it "pins a stable test database name anywhere Rails boots in test mode" do
    workflow_paths.each do |path|
      expect(test_env_blocks_for(path)).to all(include("PAID_TEST_DATABASE" => "paid_test")),
        "expected #{path} test env blocks to pin PAID_TEST_DATABASE explicitly"
    end
  end

  it "pins development and cable database names anywhere Rails boots in test mode" do
    workflow_paths.each do |path|
      expect(test_env_blocks_for(path)).to all(
        include(
          "PAID_DEVELOPMENT_DATABASE" => "paid_test",
          "PAID_DEVELOPMENT_CABLE_DATABASE" => "paid_test"
        )
      ), "expected #{path} test env blocks to pin development and cable database names explicitly"
    end
  end

  it "passes the test master key alias anywhere Rails boots in test mode" do
    workflow_paths.each do |path|
      expected_value = if path == ".github/workflows/pr-screenshots.yml"
        "${{ secrets.RAILS_TEST_KEY != '' && secrets.RAILS_TEST_KEY || secrets.RAILS_MASTER_KEY }}"
      else
        "${{ secrets.RAILS_TEST_KEY }}"
      end

      expect(test_env_blocks_for(path)).to all(include("RAILS_TEST_KEY" => expected_value)),
        "expected #{path} test env blocks to pass RAILS_TEST_KEY explicitly"
    end
  end

  it "does not export RAILS_MASTER_KEY directly anywhere Rails boots in test mode" do
    workflow_paths.each do |path|
      expect(test_env_blocks_for(path)).to all(satisfy { |env| !env.key?("RAILS_MASTER_KEY") }),
        "expected #{path} test env blocks to rely on RAILS_TEST_KEY aliasing instead of exporting RAILS_MASTER_KEY directly"
    end
  end

  it "normalizes missing test keys from RAILS_MASTER_KEY before Rails boots" do
    %w[
      .github/workflows/ci.yml
      .github/workflows/pr-screenshots-publish.yml
      .github/workflows/system_tests.yml
      .github/workflows/test_prof.yml
      .github/workflows/ephemeral_tests.yml
    ].each do |path|
      expect(normalize_steps_for(path)).to all(include("if" => "env.RAILS_TEST_KEY == ''")),
        "expected #{path} to normalize an empty RAILS_TEST_KEY"
      expect(normalize_steps_for(path).map { |step| step.fetch("env") }).to all(
        include("RAILS_MASTER_KEY_FALLBACK" => "${{ secrets.RAILS_MASTER_KEY }}")
      ), "expected #{path} to source the fallback key from RAILS_MASTER_KEY"
      expect(normalize_steps_for(path).map { |step| step.fetch("run") }).to all(
        satisfy { |run_script| fallback_key_export?(run_script) }
      ), "expected #{path} to export the fallback key into RAILS_TEST_KEY"
    end
  end

  it "allows the screenshots workflow to resolve the test key inline without GITHUB_ENV writes" do
    path = ".github/workflows/pr-screenshots.yml"

    expect(test_env_blocks_for(path)).to all(
      include("RAILS_TEST_KEY" => "${{ secrets.RAILS_TEST_KEY != '' && secrets.RAILS_TEST_KEY || secrets.RAILS_MASTER_KEY }}")
    ), "expected #{path} to resolve RAILS_TEST_KEY inline from the explicit secret or fallback master key"

    expect(normalize_steps_for(path)).to be_empty,
      "expected #{path} not to use a Normalize test master key step"
  end

  # @spec TEST-SUITE-045
  it "creates runner-backed temp and cache directories before Ruby and Node setup in test jobs" do
    %w[
      .github/workflows/ci.yml
      .github/workflows/pr-screenshots.yml
      .github/workflows/pr-screenshots-publish.yml
      .github/workflows/system_tests.yml
      .github/workflows/test_prof.yml
      .github/workflows/ephemeral_tests.yml
    ].each do |path|
      prepare_steps = prepare_workspace_cache_steps_for(path)

      expect(prepare_steps).not_to be_empty, "expected #{path} test jobs to prepare workspace cache directories"
      prepare_steps.each do |item|
        env = item.fetch(:env)
        expect(env.fetch("TMPDIR")).to eq("${{ github.workspace }}/.tmp-build") if env.key?("TMPDIR")
        expect(item.fetch(:step).fetch("run").lines.map(&:strip)).to eq(expected_cache_preparation(env))
      end
      expect(prepare_steps).to all(satisfy do |item|
        item.fetch(:prepare_index) < item.fetch(:ruby_index) &&
          item.fetch(:prepare_index) < item.fetch(:node_index)
      end), "expected #{path} to prepare cache directories before Ruby and Node setup"
    end
  end

  it "pins npm and Playwright caches into the workspace for test-mode jobs" do
    workflow_paths.each do |path|
      expect(test_env_blocks_for(path)).to all(
        include(
          "npm_config_cache" => "${{ github.workspace }}/.cache/npm",
          "PLAYWRIGHT_BROWSERS_PATH" => "${{ github.workspace }}/.cache/ms-playwright"
        )
      ), "expected #{path} test env blocks to pin npm and Playwright caches into the workspace"
    end
  end

  it "pins libpq environment variables anywhere Rails boots in test mode" do
    expected_libpq_credentials.each do |path, (expected_username, expected_password)|
      env_blocks = libpq_environment_blocks_for(path)

      expect(env_blocks).to all(
        include(
          "PGHOST" => "localhost",
          "PGPORT" => 5432
        )
      ), "expected #{path} test env blocks to pin PGHOST/PGPORT explicitly"

      expect(env_blocks).to all(
        include(
          "PGUSER" => expected_username,
          "PGPASSWORD" => expected_password
        )
      ), "expected #{path} test env blocks to pin libpq credentials explicitly"
    end
  end

  it "allocates enough shared memory for the CI test database" do
    postgres = workflow_config(".github/workflows/ci.yml")
      .fetch("jobs").fetch("test-shards").fetch("services").fetch("postgres")

    expect(postgres.fetch("options")).to include("--shm-size=512m")
  end

  # @spec TEST-SUITE-023
  it "bounds native-tool setup in every workflow that installs it" do
    native_tool_workflow_paths.each do |path|
      native_tool_steps = workflow_config(path).fetch("jobs").values.flat_map do |job|
        Array(job["steps"]).select { |step| step["name"] == "Install Temporal native build tools" }
      end

      expect(native_tool_steps).not_to be_empty, "expected #{path} to install the native tools"
      native_tool_steps.each do |step|
        expected = if path == ".github/workflows/pr-screenshots-publish.yml"
          <<~SHELL
            if [ -x bin/install-temporal-build-tools ]; then
              bin/retry-with-process-group bin/install-temporal-build-tools
            fi
          SHELL
        else
          "bin/retry-with-process-group bin/install-temporal-build-tools"
        end
        expect(step.fetch("run")).to eq(expected)
      end
    end
  end

  # @spec TEST-SUITE-023
  { "absent" => nil, "successful" => 0, "failing" => 7 }.each do |state, tool_exit|
    it "preserves bounded screenshot setup behavior with an #{state} trusted-base installer" do
      steps = workflow_config(".github/workflows/pr-screenshots-publish.yml")
        .fetch("jobs").fetch("publish").fetch("steps")
      script = steps.find { |step| step["name"] == "Install Temporal native build tools" }.fetch("run")

      Dir.mktmpdir("trusted-base-tools") do |directory|
        FileUtils.mkdir_p(File.join(directory, "bin"))
        wrapper = File.join(directory, "bin/retry-with-process-group")
        File.write(wrapper, "#!/bin/bash\nexec \"$@\"\n")
        File.chmod(0o755, wrapper)
        unless tool_exit.nil?
          installer = File.join(directory, "bin/install-temporal-build-tools")
          File.write(installer, "#!/bin/bash\necho installer-ran\nexit #{tool_exit}\n")
          File.chmod(0o755, installer)
        end

        output, error, status = Open3.capture3("bash", "--noprofile", "--norc", "-e", "-o", "pipefail",
          "-c", script, chdir: directory)

        expect(status.exitstatus).to eq(tool_exit || 0), error
        expect(output).to eq(tool_exit.nil? ? "" : "installer-ran\n")
      end
    end
  end

  # @spec TEST-SUITE-026
  it "fails the stable test check when the trusted MCP write-tool preflight fails" do
    jobs = workflow_config(".github/workflows/ci.yml").fetch("jobs")
    aggregate_test = jobs.fetch("test")
    preflight_requirement = aggregate_test.fetch("steps").find do |step|
      step["name"] == "Require every test shard to succeed"
    end

    expect(aggregate_test.fetch("needs")).to include("mcp-write-tool-inventory")
    expect(aggregate_test.fetch("if")).to include("needs.mcp-write-tool-inventory.result != 'skipped'")
    expect(preflight_requirement.fetch("env")).to include(
      "MCP_WRITE_TOOL_INVENTORY_RESULT" => "${{ needs.mcp-write-tool-inventory.result }}"
    )
    expect(preflight_requirement.fetch("run")).to include(
      'MCP write-tool inventory preflight did not succeed'
    )
  end

  # @spec TEST-SUITE-023
  it "bounds and staggers JavaScript setup in test shards" do
    jobs = workflow_config(".github/workflows/ci.yml").fetch("jobs")
    shard_setup = jobs.fetch("test-shards").fetch("steps").find { |step| step["name"] == "Install JavaScript dependencies" }
    recovery_setup = jobs.fetch("shard-recovery").fetch("steps").find { |step| step["name"] == "Install JavaScript dependencies" }

    expect(shard_setup.fetch("run")).to include('sleep "$((RSPEC_SHARD_INDEX * 3))"')
    [ shard_setup, recovery_setup ].each do |step|
      expect(step.fetch("run")).to include(
        "yarn install --frozen-lockfile --prefer-offline --network-concurrency 1 --network-timeout 300000"
      )
      expect(step.fetch("run")).to include("bin/retry-with-process-group")
    end
  end
end
