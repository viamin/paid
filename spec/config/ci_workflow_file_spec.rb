# frozen_string_literal: true

require "rails_helper"
require "psych"
require "open3"
require "tmpdir"
require Rails.root.join("scripts/lib/toolchain_pins")

class CiWorkflowFile < Pathname
end

RSpec.describe CiWorkflowFile, :no_db do
  subject(:workflow) do
    Psych.safe_load_file(
      Rails.root.join(".github/workflows/ci.yml"),
      aliases: true
    )
  end

  let(:openapi_schema) do
    Psych.safe_load_file(Rails.root.join("docs/api/openapi.yaml"), aliases: true)
  end

  let(:mobile_pact) do
    JSON.parse(Rails.root.join("docs/api/pacts/paid-mobile-api-schema.pact.json").read)
  end

  let(:postgres_pin_step) do
    workflow.fetch("jobs").fetch("lint").fetch("steps")
      .find { |step| step["name"] == "Verify Postgres image pins and client install sources are in sync" }
  end

  # Docker Hub rejects the anonymous pulls these required jobs make, so every
  # service image resolves through Google's public Docker Hub cache instead.
  # The version each reference carries stays governed by the shared PostgreSQL
  # pin registry, which preserves the prefix on rewrite.
  #
  # @spec TOOLCHAIN-PIN-036
  { "postgres" => "mirror.gcr.io/library/postgres:", "qdrant" => "mirror.gcr.io/qdrant/qdrant:" }.each do |service, prefix|
    it "routes every #{service} service image through the public cache" do
      images = workflow.fetch("jobs").values.filter_map { |job| job.dig("services", service, "image") }

      expect(images).not_to be_empty
      expect(images).to all(start_with(prefix))
    end
  end

  # @spec TEST-SUITE-003
  it "assigns every shard index an isolated set of test services" do
    job = workflow.fetch("jobs").fetch("test-shards")
    expect(job.fetch("env").fetch("RSPEC_SHARD_COUNT")).to eq("${{ needs.mcp-write-tool-inventory.outputs.shard_count }}")
    expect(job.fetch("strategy").fetch("matrix").fetch("shard"))
      .to eq("${{ fromJSON(needs.mcp-write-tool-inventory.outputs.shards) }}")
    expect(job.fetch("strategy").fetch("fail-fast")).to be(false)
    expect(job.fetch("env").fetch("RSPEC_SHARD_INDEX")).to eq("${{ matrix.shard }}")
    expect(job.fetch("services").keys).to include("postgres", "qdrant")
  end

  # @spec TEST-SUITE-020
  it "allows full shard execution paths 360 minutes before cancelling them" do
    %w[test-shards shard-recovery].each do |job_name|
      expect(workflow.fetch("jobs").fetch(job_name).fetch("timeout-minutes")).to eq(360)
    end
  end

  # @spec TEST-SUITE-026
  it "runs the complete MCP write-tool inventory contract before expensive shards" do
    preflight = workflow.fetch("jobs").fetch("mcp-write-tool-inventory")
    normalize_key_step = preflight.fetch("steps").find { |step| step["name"] == "Normalize test master key" }
    contract_step = preflight.fetch("steps").find { |step| step["name"] == "Check MCP write-tool inventory" }

    expect(preflight.fetch("timeout-minutes")).to be_between(1, 60)
    expect(preflight.fetch("steps").first.fetch("uses")).to eq("actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1")
    expect(normalize_key_step).to include("if" => "env.RAILS_TEST_KEY == ''")
    expect(normalize_key_step.fetch("env")).to include("RAILS_MASTER_KEY_FALLBACK" => "${{ secrets.RAILS_MASTER_KEY }}")
    expect(normalize_key_step.fetch("run")).to include('printf \'%s\\n\' "$RAILS_MASTER_KEY_FALLBACK"')
    expect(contract_step.fetch("run")).to include("bin/rspec spec/mcp/tools/registry_spec.rb")
    expect(contract_step.fetch("run")).to include("elapsed_seconds")
    shards = workflow.fetch("jobs").fetch("test-shards")
    expect(shards.fetch("needs")).to include("mcp-write-tool-inventory")
    expect(shards.fetch("if")).not_to include("always()")
  end

  # @spec TEST-SUITE-050
  it "runs the full queue inventory in the required preflight before impact planning" do
    steps = workflow.fetch("jobs").fetch("mcp-write-tool-inventory").fetch("steps")
    inventory = steps.find { |step| step["name"] == "Check ApplicationJob queue assignments" }

    expect(inventory).not_to be_nil
    expect(inventory.fetch("run")).to include("bin/rspec spec/config/application_job_queue_priority_spec.rb")
    expect(steps.index(inventory)).to be < steps.index { |step| step["name"] == "Plan test impact" }
    expect(workflow.fetch("jobs").fetch("test-shards").fetch("needs")).to include("mcp-write-tool-inventory")
  end

  # @spec TEST-SUITE-050
  it "records queue preflight duration without losing the command exit status" do
    steps = workflow.fetch("jobs").fetch("mcp-write-tool-inventory").fetch("steps")
    script = steps.find { |step| step["name"] == "Check ApplicationJob queue assignments" }.fetch("run")

    [ 0, 42 ].each do |exit_code|
      status, summary = run_queue_inventory(script, exit_code)
      expect(status.exitstatus).to eq(exit_code)
      expect(summary).to match(/ApplicationJob queue inventory elapsed: \d+s/)
    end
  end

  # @spec TEST-SUITE-020
  it "bounds dependency installation to the external process-group supervisor in shard jobs" do
    %w[test-shards shard-recovery].each do |job_name|
      install_step = workflow.fetch("jobs").fetch(job_name).fetch("steps")
        .find { |step| step["name"] == "Install JavaScript dependencies" }

      expect(install_step.fetch("run")).to include("bin/retry-with-process-group")
    end
  end

  # @spec TEST-SUITE-006
  it "fails the stable test check when any shard fails or is cancelled" do
    job = workflow.fetch("jobs").fetch("test")
    expect(job.fetch("needs")).to eq([ "mcp-write-tool-inventory", "test-shards", "shard-status", "shard-recovery" ])
    expect(job.fetch("if")).to include("always()")
    gate = job.fetch("steps").first.fetch("run")
    %w[success failure cancelled skipped].each do |result|
      _stdout, _stderr, status = Open3.capture3(
        { "MCP_WRITE_TOOL_INVENTORY_RESULT" => "success", "SHARD_RESULT" => result },
        "sh", "-c", gate
      )
      expect(status.success?).to eq(result == "success")
    end
  end

  # @spec TEST-SUITE-026
  it "fails the stable test check when a trusted preflight fails" do
    job = workflow.fetch("jobs").fetch("test")
    gate = job.fetch("steps").first.fetch("run")

    [ "failure", "cancelled" ].each do |result|
      _stdout, _stderr, status = Open3.capture3(
        { "MCP_WRITE_TOOL_INVENTORY_RESULT" => result, "SHARD_RESULT" => "skipped" },
        "sh", "-c", gate
      )
      expect(status).not_to be_success
    end
  end

  # @spec TEST-SUITE-006 @spec TEST-SUITE-018
  it "lets recovery satisfy only platform-dropped shards" do
    gate = workflow.fetch("jobs").fetch("test").fetch("steps").first.fetch("run")
    expectations = [
      # shards result, classification, recovery, failing legs, check passes
      [ "success", nil, nil, nil, true ],
      [ "failure", "success", "success", "", true ],
      [ "failure", "success", "skipped", "", false ],
      [ "failure", "failure", "skipped", "", false ],
      [ "failure", "success", "success", "2", false ],
      [ "failure", "success", "failure", "", false ],
      [ "cancelled", nil, nil, nil, false ]
    ]

    expectations.each do |shards, classification, recovery, failing, expected|
      env = { "MCP_WRITE_TOOL_INVENTORY_RESULT" => "success", "SHARD_RESULT" => shards }
      env["SHARD_STATUS_RESULT"] = classification if classification
      env["RECOVERY_RESULT"] = recovery if recovery
      env["FAILING_SHARDS"] = failing unless failing.nil?

      _stdout, _stderr, status = Open3.capture3(env, "sh", "-c", gate)
      expect(status.success?).to eq(expected)
    end
  end

  # @spec TEST-SUITE-018
  it "classifies platform-dropped shard legs separately from failing legs" do
    job = workflow.fetch("jobs").fetch("shard-status")
    classify = job.fetch("steps").first

    expect(job.fetch("needs")).to eq([ "test-shards", "mcp-write-tool-inventory" ])
    expect(job.fetch("if")).to include("always()")
    expect(job.fetch("if")).to include("needs.test-shards.result != 'success'")
    expect(job.fetch("permissions")).to eq("actions" => "read")
    expect(job.fetch("outputs")).to eq(
      "recoverable" => "${{ steps.classify.outputs.recoverable }}",
      "failing" => "${{ steps.classify.outputs.failing }}"
    )
    expect(classify.fetch("id")).to eq("classify")
    expect(classify.fetch("env")).to include(
      "SHARD_COUNT" => workflow.fetch("jobs").fetch("test-shards").fetch("env").fetch("RSPEC_SHARD_COUNT")
    )
    expect(classify.fetch("run")).to include("actions/runs/${GITHUB_RUN_ID}/jobs")
  end

  # @spec TEST-SUITE-018
  it "records every expected shard leg as recoverable, succeeding, or failing" do
    run = workflow.fetch("jobs").fetch("shard-status").fetch("steps").first.fetch("run")

    expect(run).to include("for attempt in 1 2 3 4 5")
    expect(run).to include("jq -e")
    expect(run).to include('select(.name == $name)')
    expect(run).to include('test-shard ($index)')
    expect(run).to include("recoverable=")
    expect(run).to include("failing=")
  end

  # @spec TEST-SUITE-018
  it "gates shard recovery on a completed classification with recoverable legs" do
    job = workflow.fetch("jobs").fetch("shard-recovery")

    expect(job.fetch("needs")).to eq([ "shard-status", "mcp-write-tool-inventory" ])
    expect(job.fetch("if")).to include("needs.shard-status.result == 'success'")
    expect(job.fetch("if")).to include("needs.shard-status.outputs.recoverable != ''")
    expect(job.fetch("services").keys).to include("postgres", "qdrant")
    expect(job.fetch("env")).to include(
      "RECOVERABLE" => "${{ needs.shard-status.outputs.recoverable }}",
      "RSPEC_SHARD_COUNT" => workflow.fetch("jobs").fetch("test-shards").fetch("env").fetch("RSPEC_SHARD_COUNT")
    )
  end

  # @spec TEST-SUITE-025
  it "does not start dropped-shard recovery after workflow cancellation while retaining artifact bookkeeping" do
    job = workflow.fetch("jobs").fetch("shard-recovery")
    recovery_condition = job.fetch("if")
    artifact_steps = job.fetch("steps").select { |step| step.fetch("name", "").start_with?("Upload recovered shard") }

    expect(recovery_condition).to include("always()")
    expect(recovery_condition).to include("!cancelled()")
    expect(artifact_steps).not_to be_empty
    expect(artifact_steps).to all(include("if" => a_string_including("always()")))
  end

  # @spec TEST-SUITE-025 TEST-SUITE-026
  it "does not start the stable test aggregate after its preflight is cancelled" do
    condition = workflow.fetch("jobs").fetch("test").fetch("if")

    expect(condition).to include("needs.mcp-write-tool-inventory.result != 'cancelled'")
  end

  # @spec TEST-SUITE-018 @spec POSTGRESQL-PERSISTENCE-002
  it "recovers dropped legs under the restricted runtime role without a fixed shard index" do
    env = workflow.fetch("jobs").fetch("shard-recovery").fetch("env")

    expect(env).to include(
      "DATABASE_URL" => "postgres://paid_runtime:paid_runtime@localhost:5432/paid_test",
      "PGUSER" => "paid_runtime",
      "PGPASSWORD" => "paid_runtime"
    )
    expect(env).not_to have_key("RSPEC_SHARD_INDEX")
  end

  # @spec TEST-SUITE-018
  it "re-runs exactly the recoverable legs keeping one coverage report per leg" do
    run = workflow.fetch("jobs").fetch("shard-recovery").fetch("steps")
      .find { |step| step["name"] == "Run recovered shards" }.fetch("run")

    expect(run).to include("for index in $RECOVERABLE")
    expect(run).to include('export RSPEC_SHARD_INDEX="$index"')
    expect(run).to include("bin/rspec-shard")
    expect(run).to include('--out "tmp/rspec-shard-$index.json"')
    expect(run).to include("rm -f coverage/.resultset.json")
    expect(run).to include("tmp/recovered/rspec-shard-$index/coverage/.resultset.json")
    # Shard 0 also owns the query-performance slice in the matrix.
    expect(run).to include("bin/rspec spec/performance")
  end

  # @spec TEST-SUITE-018 @spec TEST-SUITE-006
  it "uploads each recovered leg under the matrix artifact contract" do
    steps = workflow.fetch("jobs").fetch("shard-recovery").fetch("steps")

    (0..3).each do |index|
      upload = steps.find { |step| step["name"] == "Upload recovered shard #{index} report" }
      expect(upload.fetch("if")).to include("contains(needs.shard-status.outputs.recoverable, '#{index}')")
      expect(upload.fetch("with")).to include(
        "name" => "rspec-shard-#{index}",
        "if-no-files-found" => "error",
        "include-hidden-files" => true
      )
    end
  end

  it "passes the expected test credentials to the database-backed ci jobs" do
    jobs = workflow.fetch("jobs")

    expect(jobs.fetch("test-shards").fetch("env")).to include(
      "SECRET_KEY_BASE" => "test-secret-key-base",
      "RAILS_TEST_KEY" => "${{ secrets.RAILS_TEST_KEY }}",
      "PAID_DEVELOPMENT_DATABASE" => "paid_test",
      "PAID_DEVELOPMENT_CABLE_DATABASE" => "paid_test",
      "PAID_TEST_DATABASE" => "paid_test"
    )
    expect(jobs.fetch("performance").fetch("env")).to include(
      "SECRET_KEY_BASE" => "test-secret-key-base",
      "RAILS_TEST_KEY" => "${{ secrets.RAILS_TEST_KEY }}",
      "PAID_DEVELOPMENT_DATABASE" => "paid_test",
      "PAID_DEVELOPMENT_CABLE_DATABASE" => "paid_test",
      "PAID_TEST_DATABASE" => "paid_test"
    )
  end

  # @spec POSTGRESQL-PERSISTENCE-002
  it "uses a dedicated runtime role and checks Docker availability" do
    job = workflow.fetch("jobs").fetch("test-shards")
    env = job.fetch("env")
    postgres = job.fetch("services").fetch("postgres")
    docker_step = job.fetch("steps").find { |step| step["name"] == "Verify Docker availability" }

    expect(env).to include(
      "DATABASE_URL" => "postgres://paid_runtime:paid_runtime@localhost:5432/paid_test",
      "DB_USERNAME" => "paid_runtime",
      "PGUSER" => "paid_runtime",
      "DB_PASSWORD" => "paid_runtime",
      "PGPASSWORD" => "paid_runtime",
      "PGOPTIONS" => "-c paid.bypass_tenant_rls=true"
    )
    expect(postgres.fetch("env")).to include(
      "POSTGRES_USER" => "postgres",
      "POSTGRES_PASSWORD" => "postgres"
    )
    expect(docker_step).to include("run" => "docker info")
  end

  # @spec TEST-SUITE-003
  it "polls PostgreSQL health quickly only during startup" do
    options = workflow.fetch("jobs").fetch("test-shards").fetch("services").fetch("postgres").fetch("options")

    expect(options).to include(
      '--health-cmd="pg_isready -h localhost -U postgres"',
      "--health-interval=10s",
      "--health-start-period=30s",
      "--health-start-interval=1s",
      "--health-timeout=5s",
      "--health-retries=5"
    )
  end

  it "provisions CI prerequisites before schema setup" do
    steps = workflow.fetch("jobs").fetch("test-shards").fetch("steps")
    database_step = steps.find { |step| step["name"] == "Set up database" }

    %w[Verify\ Docker\ availability Create\ application\ database\ role].each do |name|
      prerequisite = steps.find { |step| step["name"] == name }
      expect(steps.index(prerequisite)).to be < steps.index(database_step)
    end
  end

  it "creates the runtime role without superuser or row-level-security bypass privileges" do
    job = workflow.fetch("jobs").fetch("test-shards")
    role_step = job.fetch("steps").find { |step| step["name"] == "Create application database role" }
    sql = role_step.fetch("run").split("<<'SQL'\n", 2).last.split("\nSQL", 2).first

    expect(role_step.fetch("env")).to include("PGPASSWORD" => "postgres")
    expect(sql).not_to match(/^\s*#/) # PostgreSQL comments begin with --, not #.
    expect(role_step.fetch("run")).to include(
      'psql -v ON_ERROR_STOP=1 -h "$DB_HOST" -U postgres -d postgres',
      "CREATE ROLE paid_runtime LOGIN CREATEDB CREATEROLE NOSUPERUSER NOBYPASSRLS PASSWORD 'paid_runtime';",
      "WHERE rolname = 'paid_runtime'",
      "AND rolcanlogin\n      AND rolcreatedb",
      "AND rolcreaterole",
      "AND NOT rolsuper",
      "AND NOT rolbypassrls",
      "RAISE EXCEPTION 'paid_runtime must not have SUPERUSER or BYPASSRLS';",
      "PGPASSWORD=paid_runtime psql -v ON_ERROR_STOP=1 -h \"$DB_HOST\" -U paid_runtime -d postgres"
    )
  end


  it "verifies workflow jobs install the matching PGDG postgres client major package" do
    lint_step = postgres_pin_step

    expect(lint_step.fetch("run")).to include('workflow_client="postgresql-client-${major}"')
    expect(lint_step.fetch("run")).to include(
      'check_contains .github/workflows/ci.yml "$workflow_client" ".github/workflows/ci.yml must install $workflow_client"'
    )
    expect(lint_step.fetch("run")).to include(
      'check_contains .github/workflows/ci.yml "apt.postgresql.org/pub/repos/apt" ".github/workflows/ci.yml must install PostgreSQL client tools from PGDG"'
    )
  end

  # PGDG's package revision is not derivable from the upstream version: the
  # same release ships as +1 for one version and +2 for the next, so a check
  # that hardcodes the revision rejects correct pins.
  #
  # @spec TOOLCHAIN-PIN-024
  it "matches the image client package revision instead of assuming it" do
    run = postgres_pin_step.fetch("run")

    expect(run).to include(%q(printf 'postgresql-client-%s=%s-[0-9]+\\\\.pgdg%s\\\\+[0-9]+'))
    expect(run).to include(%q(check_matches .devcontainer/Dockerfile "$bookworm_client"))
    expect(run).to include(%q(check_matches Dockerfile "$trixie_client"))
    expect(run).to include(%q(check_matches docker/agent/Dockerfile "$noble_client"))
    expect(run).not_to include(%q(pgdg12+1"))
  end

  # @spec TOOLCHAIN-PIN-024
  it "ties every image client package to the pinned server version" do
    run = postgres_pin_step.fetch("run")

    expect(run).to include(%q(escaped_version="${version//./\\\\.}"))
    expect(run).to include(%q{bookworm_client="$(client_pattern 12)"})
    expect(run).to include(%q{trixie_client="$(client_pattern 13)"})
    expect(run).to include(%q{noble_client="$(client_pattern 24\\\\.04)"})
  end

  # The CI check and the shared registry must cover the same files, or one of
  # them stops seeing a drift the other one would catch.
  #
  # @spec TOOLCHAIN-PIN-024
  it "checks every compose file and workflow the shared pin group covers" do
    run = postgres_pin_step.fetch("run")
    listed = run[/postgres_files=\((.*?)\)/m, 1].to_s.split(/\s+/).reject(&:empty?)

    expect(listed).to match_array(
      ToolchainPins::POSTGRES_IMAGE_PATHS - ToolchainPins::POSTGRES_SERVICE_DEFAULTS.keys
    )
  end

  # The mutation workflow declares the pinned server in two service blocks, so
  # a drift in either one has to fail the check instead of the check reading
  # only the first declaration it finds.
  #
  # @spec TOOLCHAIN-PIN-024
  it "fails the pin check when the mutation workflow drifts from the shared version" do
    Dir.mktmpdir do |directory|
      root = Pathname(directory)
      copy_pin_check_files(root)
      drifted = root.join(".github/workflows/mutation.yml")
      drifted.write(drifted.read.sub("postgres:16.15", "postgres:16.14"))

      stdout, _stderr, status = run_pin_check(root)

      expect(status).not_to be_success
      expect(stdout).to include("Postgres image pins disagree within .github/workflows/mutation.yml")
    end
  end

  # @spec TOOLCHAIN-PIN-024
  it "passes the pin check for the pinned workflows in the repository" do
    Dir.mktmpdir do |directory|
      root = Pathname(directory)
      copy_pin_check_files(root)

      stdout, _stderr, status = run_pin_check(root)

      expect(status).to be_success, stdout
    end
  end

  # @spec TEST-SUITE-024
  it "bounds checksum-verified ast-grep installation in every shard path" do
    %w[test-shards shard-recovery].each do |job_name|
      install_step = workflow.fetch("jobs").fetch(job_name).fetch("steps")
        .find { |step| step["name"] == "Install ast-grep" }
      run = install_step.fetch("run")

      expect(run).to include('mkdir -p "$HOME/.local/bin"')
      expect(run).to include('echo "$HOME/.local/bin" >> "$GITHUB_PATH"')
      expect(run).to include("DEPENDENCY_SETUP_TIMEOUT=90s")
      expect(run).to include("DEPENDENCY_SETUP_BACKOFF_SECONDS=10")
      expect(run).to include("bin/retry-with-process-group bash -c")
      expect(run).to include('INSTALL_DIR="$HOME/.local/bin" bin/install-ast-grep')
    end
  end

  # @spec TEST-SUITE-063
  it "restores a pin-derived ast-grep binary cache in every shard path" do
    %w[test-shards shard-recovery].each do |job_name|
      steps = workflow.fetch("jobs").fetch(job_name).fetch("steps")
      cache_step = steps.find { |step| step["name"] == "Restore ast-grep binary cache" }
      install_step = steps.find { |step| step["name"] == "Install ast-grep" }

      expect(steps.index(cache_step)).to be < steps.index(install_step)
      expect(cache_step.fetch("uses")).to eq("actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9")
      # A cache-service failure leaves the bounded release download in force.
      expect(cache_step.fetch("continue-on-error")).to be(true)
      expect(cache_step.fetch("env")).to include(
        "AST_GREP_INSTALLER_HASH" => "${{ hashFiles('bin/install-ast-grep') }}"
      )
      with = cache_step.fetch("with")
      expect(with.fetch("path")).to eq("${{ env.AST_GREP_CACHE_DIR }}")
      expect(with.fetch("key")).to eq(
        "ast-grep-${{ runner.os }}-${{ runner.arch }}-${{ env.AST_GREP_INSTALLER_HASH }}"
      )

      prepare_step = steps.find { |step| step["name"] == "Prepare workspace cache directories" }
      expect(prepare_step.fetch("run")).to include('echo "AST_GREP_CACHE_DIR=$AST_GREP_CACHE_DIR"')
      expect(install_step.fetch("run")).not_to include("AST_GREP_CACHE_DIR=")
    end
  end

  # @spec TOOLCHAIN-PIN-055
  it "derives the ast-grep cache from the installer pin instead of a second version declaration" do
    %w[test-shards shard-recovery].each do |job_name|
      steps = workflow.fetch("jobs").fetch(job_name).fetch("steps")
      cache_step = steps.find { |step| step["name"] == "Restore ast-grep binary cache" }
      install_run = steps.find { |step| step["name"] == "Install ast-grep" }.fetch("run")

      expect(cache_step.fetch("with").fetch("key")).to include("${{ env.AST_GREP_INSTALLER_HASH }}")
      expect(install_run).not_to include("AST_GREP_VERSION=")
      expect(cache_step.fetch("with").fetch("key")).not_to match(/\d+\.\d+\.\d+/)
    end
  end

  # @spec TEST-SUITE-024
  it "sets bounded ast-grep download timeouts" do
    installer = Rails.root.join("bin/install-ast-grep").read
    expect(installer).to include('--connect-timeout "${AST_GREP_DOWNLOAD_CONNECT_TIMEOUT:-15}"')
    expect(installer).to include('--max-time "${AST_GREP_DOWNLOAD_MAX_TIME:-300}"')
    expect(installer).to include('sha256sum -c -')

    %w[test-shards shard-recovery].each do |job_name|
      run = workflow.fetch("jobs").fetch(job_name).fetch("steps")
        .find { |step| step["name"] == "Install ast-grep" }.fetch("run")

      expect(run).to include("AST_GREP_DOWNLOAD_CONNECT_TIMEOUT=15")
      expect(run).to include("AST_GREP_DOWNLOAD_MAX_TIME=60")
    end
  end

  # @spec TEST-SUITE-023
  it "uses the process-group supervisor to retry dependency installation in shard jobs" do
    %w[test-shards shard-recovery].each do |job_name|
      install_step = workflow.fetch("jobs").fetch(job_name).fetch("steps")
        .find { |step| step["name"] == "Install JavaScript dependencies" }
      run = install_step.fetch("run")

      expect(run).to include(
        "bin/retry-with-process-group bash -c 'yarn install --frozen-lockfile --prefer-offline --network-concurrency 1 " \
        "--network-timeout 300000 && bin/yarn-postinstall'"
      )
    end
  end

  # @spec TEST-SUITE-023
  it "staggers the test-shards dependency install by shard index before supervision starts" do
    install_step = workflow.fetch("jobs").fetch("test-shards").fetch("steps")
      .find { |step| step["name"] == "Install JavaScript dependencies" }

    expect(install_step.fetch("run")).to include('sleep "$((RSPEC_SHARD_INDEX * 3))"')
  end

  # @spec TOOLCHAIN-PIN-028
  it "keeps PostgreSQL client installation retries within a shard setup budget" do
    %w[test-shards shard-recovery].each do |job_name|
      install_step = workflow.fetch("jobs").fetch(job_name).fetch("steps")
        .find { |step| step["name"] == "Install PostgreSQL client" }
      run = install_step.fetch("run")

      expect(run).to include("curl -fsSL --connect-timeout 10 --max-time 20")
      expect(run).to include("sudo timeout 5m apt-get")
      expect(run).not_to include("curl -fsSL --retry")
      expect(run).not_to include("sudo timeout 90s apt-get")
    end
  end

  # @spec TEST-SUITE-003
  it "falls back to an uncached Ruby setup when the Bundler cache service fails" do
    workflow.fetch("jobs").except("test").each_value do |job|
      steps = job.fetch("steps")
      setup_index = steps.index { |step| step["name"] == "Set up Ruby" }
      next unless setup_index

      setup_step = steps.fetch(setup_index)
      recovery_step = steps.fetch(setup_index + 1)
      install_step = steps.fetch(setup_index + 2)

      expect(setup_step).to include("id" => "setup_ruby", "continue-on-error" => true)
      expect(recovery_step).to include(
        "name" => "Recover Ruby dependencies after cache failure",
        "if" => "steps.setup_ruby.outcome == 'failure'"
      )
      expect(recovery_step.fetch("with")).to include("bundler-cache" => false)
      expect(install_step).to include(
        "name" => "Install Ruby dependencies after cache failure",
        "if" => "steps.setup_ruby.outcome == 'failure'",
        "run" => "bundle install --jobs 4 --retry 3"
      )
    end
  end

  it "fetches full git history for the test job checkout" do
    checkout_step = workflow.fetch("jobs").fetch("test-shards").fetch("steps")
      .find { |step| step["name"] == "Checkout code" }

    expect(checkout_step.fetch("with")).to include(
      "fetch-depth" => 0,
      "persist-credentials" => false
    )
  end

  # @spec MOBILE-API-017 MOBILE-API-018
  it "prepares a Rails app for mobile contract verification" do
    contract_jobs.each do |job|
      expect(job.fetch("env")).to include("RAILS_ENV" => "test")
      expect(job_steps(job)).to include("Set up database", "Create mobile API bearer token", "Start Rails server")
    end
  end

  # @spec MOBILE-API-017
  it "verifies the mobile consumer Pact" do
    expect(step_run(pact_job, "Verify mobile consumer Pact")).to include(
      "pact_provider_verifier_compatibility", "pact-provider-verifier", "docs/api/pacts/paid-mobile-api-schema.pact.json",
      "--provider-base-url=http://127.0.0.1:3000", "--fail-if-no-pacts-found"
    )
  end

  # @spec MOBILE-API-017
  it "declares Rails' JSON content type for the interim Pact response" do
    response = mobile_pact.fetch("interactions").first.fetch("response")

    expect(response.fetch("headers")).to include("Content-Type" => "application/json; charset=utf-8")
  end

  # @spec MOBILE-API-018
  it "fuzzes only the selected safe mobile API operations" do
    fuzz_command = step_run(schemathesis_job, "Fuzz mobile API contract")

    expect(fuzz_command).to include(
      "for attempt in 1 2 3", "Schemathesis contract fuzzing failed",
      "schemathesis==4.6.0", "--constraint .github/schemathesis-constraints.txt",
      "--retries 5", "--timeout 60",
      "--include-path /inbox/entries/{entry_id}",
      "--include-path /inbox/entries/{entry_id}/chat",
      "--phases examples,fuzzing", "--mode positive",
      'run_schemathesis "$MOBILE_API_READ_TOKEN"',
      'run_schemathesis "$MOBILE_API_MUTATION_TOKEN"',
      "--exclude-operation-id sendChatMessage",
      "--exclude-operation-id resolveChatToolCall"
    )
    expect(fuzz_command).not_to include("--include-method GET")
    expect(Rails.root.join(".github/schemathesis-constraints.txt").read).to eq("hypothesis==6.168.3\n")
  end

  # @spec MOBILE-API-006 MOBILE-API-018
  it "seeds the documented inbox entry example for successful fuzzing" do
    fixture_step = step_run(schemathesis_job, "Create mobile API bearer token")
    pact_fixture_step = step_run(pact_job, "Create mobile API bearer token")

    expect(fixture_step).to include(
      "GithubToken.create!", "Project.create!", "Issue.create!", "ChatSession.create!",
      "id: 4_241", 'paid_state: "needs_input"', "needs_input_questions:",
      "clarifying_question_issue: issue",
      "allowed_github_usernames: [ \"mobile-schema-fuzzer\" ]",
      "MOBILE_API_READ_TOKEN", "MOBILE_API_MUTATION_TOKEN"
    )
    expect(pact_fixture_step).to include('allowed_github_usernames: [ "mobile-contract-verifier" ]')
    expect(openapi_schema.fetch("components").fetch("parameters").fetch("EntryId").fetch("schema")).to include(
      "example" => "clarifying_questions:4241"
    )
  end

  # @spec MOBILE-API-010 MOBILE-API-018
  it "limits conditional polling headers to the strong ETags the API emits" do
    schema = openapi_schema.fetch("components").fetch("parameters").fetch("IfNoneMatch").fetch("schema")

    expect(schema).to include("pattern" => '^"[0-9a-f]{64}"$')
  end

  # @spec AUTO-PICK-QUEUE-015 MOBILE-API-008 MOBILE-API-018
  it "limits inbox entry IDs to queue IDs that the API can resolve" do
    schema = openapi_schema.fetch("components").fetch("parameters").fetch("EntryId").fetch("schema")

    pattern = schema.fetch("pattern")
    expect(pattern).to include("clarifying_questions", "test_review_pending", ":[1-9][0-9]{0,18}")
    expect(pattern).to include("dependency_cycle:[0-9a-f]{20}")
    expect(pattern).to include(":")
    expect(pattern).not_to include("%3A")
  end

  # @spec AUTO-PICK-QUEUE-015 MOBILE-API-006 MOBILE-API-008 MOBILE-API-018
  it "bounds opaque inbox cursors and entry IDs" do
    parameters = openapi_schema.fetch("components").fetch("parameters")

    expect(parameters.fetch("EntryId").fetch("schema")).to include("maxLength" => 40)
    expect(parameters.fetch("InboxCursor").fetch("schema")).to include(
      "maxLength" => 40,
      "pattern" => parameters.fetch("EntryId").fetch("schema").fetch("pattern")
    )
  end

  private

  def contract_jobs
    [ pact_job, schemathesis_job ]
  end

  def pact_job
    workflow.fetch("jobs").fetch("pact-provider-verification")
  end

  def schemathesis_job
    workflow.fetch("jobs").fetch("schemathesis")
  end

  def job_steps(job)
    job.fetch("steps").map { |step| step["name"] }
  end

  def step_run(job, name)
    job.fetch("steps").find { |step| step["name"] == name }.fetch("run")
  end

  # The check reads the files it names, so copy exactly those into the
  # temporary root and let the script run against a known tree.
  def copy_pin_check_files(root)
    script = postgres_pin_step.fetch("run")
    listed = script[/postgres_files=\((.*?)\)/m, 1].to_s.split(/\s+/).reject(&:empty?)
    called = script.scan(/(?:extract_postgres_versions|check_matches|check_contains)\s+(\S+)/).flatten

    (listed + called).uniq.select { |path| Rails.root.join(path).exist? }.each do |path|
      target = root.join(path)
      FileUtils.mkdir_p(target.dirname)
      FileUtils.cp(Rails.root.join(path), target)
    end
  end

  def run_pin_check(root)
    Open3.capture3(
      "bash", "-e", "-c", postgres_pin_step.fetch("run"), chdir: root.to_s
    )
  end

  def run_queue_inventory(script, exit_code)
    Dir.mktmpdir do |directory|
      command = File.join(directory, "bin/rspec")
      FileUtils.mkdir_p(File.dirname(command))
      File.write(command, "#!/bin/sh\nexit #{exit_code}\n")
      File.chmod(0o755, command)
      summary = File.join(directory, "summary")
      File.write(summary, "")
      _output, _error, status = Open3.capture3(
        { "GITHUB_STEP_SUMMARY" => summary }, "bash", "-e", "-c", script, chdir: directory
      )
      [ status, File.read(summary) ]
    end
  end
end
