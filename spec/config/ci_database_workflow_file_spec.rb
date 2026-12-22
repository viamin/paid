# frozen_string_literal: true

require "spec_helper"
require "pathname"
require "psych"

class CiDatabaseWorkflowFile < Pathname
end

RSpec.describe CiDatabaseWorkflowFile, :no_db do
  let(:repository_root) { Pathname.new(File.expand_path("../..", __dir__)) }

  workflow_expectations = {
    ".github/workflows/ci.yml" => {
      "test-shards" => {
        "runner_temp" => true,
        "ast_grep_cache" => true,
        "db_username" => "paid_runtime",
        "db_password" => "paid_runtime",
        "database_url" => "postgres://paid_runtime:paid_runtime@localhost:5432/paid_test",
        "cable_database_url" => "postgres://paid_runtime:paid_runtime@localhost:5432/paid_test",
        "creates_application_role" => true,
        "retries_database_setup" => true
      },
      "shard-recovery" => {
        "runner_temp" => true,
        "ast_grep_cache" => true,
        "db_username" => "paid_runtime",
        "db_password" => "paid_runtime",
        "database_url" => "postgres://paid_runtime:paid_runtime@localhost:5432/paid_test",
        "cable_database_url" => "postgres://paid_runtime:paid_runtime@localhost:5432/paid_test",
        "creates_application_role" => true,
        "retries_database_setup" => true
      },
      "shard-recovery" => {
        "runner_temp" => true,
        "db_username" => "paid_runtime",
        "db_password" => "paid_runtime",
        "database_url" => "postgres://paid_runtime:paid_runtime@localhost:5432/paid_test",
        "cable_database_url" => "postgres://paid_runtime:paid_runtime@localhost:5432/paid_test",
        "creates_application_role" => true,
        "retries_database_setup" => true
      },
      "performance" => {
        "db_username" => "paid_runtime",
        "db_password" => "paid_runtime",
        "database_url" => "postgres://paid_runtime:paid_runtime@localhost:5432/paid_test",
        "creates_application_role" => true
      }
    },
    ".github/workflows/system_tests.yml" => {
      "system" => {
        "db_username" => "paid",
        "db_password" => "paid",
        "database_url" => "postgres://paid:paid@localhost:5432/paid_test",
        "creates_application_role" => true,
        "retries_database_setup" => true
      }
    },
    ".github/workflows/pr-screenshots.yml" => {
      "capture" => {
        "db_username" => "paid",
        "db_password" => "paid",
        "database_url" => "postgres://paid:paid@localhost:5432/paid_test",
        "creates_application_role" => true
      }
    },
    ".github/workflows/test_prof.yml" => {
      "profile" => {
        "runner_temp" => true,
        "db_username" => "paid_runtime",
        "db_password" => "paid_runtime",
        "creates_application_role" => false
      }
    },
    ".github/workflows/ephemeral_tests.yml" => {
      "run-tests" => {
        "db_username" => "postgres",
        "db_password" => "postgres",
        "creates_application_role" => false
      }
    }
  }.freeze

  workflow_expectations.each do |workflow_path, jobs|
    context workflow_path do
      subject(:workflow) { Psych.safe_load_file(repository_root.join(workflow_path), aliases: true) }

      def expected_test_database_env(expectations)
        {
          "PAID_DEVELOPMENT_DATABASE" => "paid_test",
          "PAID_DEVELOPMENT_CABLE_DATABASE" => "paid_test",
          "PAID_TEST_DATABASE" => "paid_test",
          "PGHOST" => "localhost",
          "PGPORT" => 5432,
          "PGUSER" => expectations.fetch("db_username"),
          "PGPASSWORD" => expectations.fetch("db_password"),
          "DB_USERNAME" => expectations.fetch("db_username"),
          "DB_PASSWORD" => expectations.fetch("db_password"),
          "YARN_CACHE_FOLDER" => "${{ github.workspace }}/.cache-yarn",
          "XDG_CACHE_HOME" => "${{ github.workspace }}/.cache",
          "npm_config_cache" => "${{ github.workspace }}/.cache/npm",
          "PLAYWRIGHT_BROWSERS_PATH" => "${{ github.workspace }}/.cache/ms-playwright"
        }.tap do |env|
          env["TMPDIR"] = "${{ github.workspace }}/.tmp-build" unless expectations["runner_temp"]
        end
      end

      def expect_database_connection_env!(job, expectations)
        if expectations.key?("database_url")
          expect(job.fetch("env")).to include("DATABASE_URL" => expectations.fetch("database_url"))
        else
          expect(job.fetch("env")).not_to have_key("DATABASE_URL")
        end

        if expectations.key?("cable_database_url")
          expect(job.fetch("env")).to include("CABLE_DATABASE_URL" => expectations.fetch("cable_database_url"))
        else
          expect(job.fetch("env")).not_to have_key("CABLE_DATABASE_URL")
        end
      end

      def expected_ci_migrations_env
        {
          "PAID_DEVELOPMENT_DATABASE" => "paid_test",
          "PAID_DEVELOPMENT_CABLE_DATABASE" => "paid_test",
          "PAID_TEST_DATABASE" => "paid_test",
          "RAILS_TEST_KEY" => "${{ secrets.RAILS_TEST_KEY }}",
          "DATABASE_URL" => "postgres://postgres:postgres@localhost:5432/paid_test",
          "PGHOST" => "localhost",
          "PGPORT" => 5432,
          "PGUSER" => "postgres",
          "PGPASSWORD" => "postgres",
          "DB_USERNAME" => "postgres",
          "DB_PASSWORD" => "postgres"
        }
      end

      def expected_cache_preparation(expectations)
        return [
          'export TMPDIR="$RUNNER_TEMP/paid-build-tmp"',
          'export AST_GREP_CACHE_DIR="${XDG_CACHE_HOME}/ast-grep"',
          '{',
          'echo "TMPDIR=$TMPDIR"',
          'echo "AST_GREP_CACHE_DIR=$AST_GREP_CACHE_DIR"',
          '} >> "$GITHUB_ENV"',
          'mkdir -p "$TMPDIR" "$YARN_CACHE_FOLDER" "$AST_GREP_CACHE_DIR" "$npm_config_cache" "$PLAYWRIGHT_BROWSERS_PATH"'
        ] if expectations["ast_grep_cache"]

        commands = [ 'mkdir -p "$TMPDIR" "$YARN_CACHE_FOLDER" "$XDG_CACHE_HOME" "$npm_config_cache" "$PLAYWRIGHT_BROWSERS_PATH"' ]
        commands.unshift('export TMPDIR="$RUNNER_TEMP/paid-build-tmp"', 'echo "TMPDIR=$TMPDIR" >> "$GITHUB_ENV"') if expectations["runner_temp"]
        commands
      end

      jobs.each do |job_name, expectations|
        it "uses the expected database connection flow for #{job_name}" do
          job = workflow.fetch("jobs").fetch(job_name)
          step_names = job.fetch("steps").map { |step| step["name"] }

          expect(job.fetch("env")).to include(expected_test_database_env(expectations))

          expect_database_connection_env!(job, expectations)

          if expectations.fetch("creates_application_role")
            expect(step_names).to include("Create application database role")
          else
            expect(step_names).not_to include("Create application database role")
          end
        end

        if expectations.fetch("creates_application_role")
          # @spec POSTGRESQL-PERSISTENCE-002
          it "retries application-role setup for #{job_name}" do
            job = workflow.fetch("jobs").fetch(job_name)
            role_step = job.fetch("steps").find { |step| step["name"] == "Create application database role" }

            expect(role_step.fetch("env")).to include("PGPASSWORD" => "postgres")
            expect(role_step.fetch("run")).to include("for attempt in 1 2 3")
            expect(role_step.fetch("run")).to include("pg_isready -h \"$DB_HOST\" -U postgres -d postgres")
          end
        end

        it "installs the PGDG postgres client major package for #{job_name}" do
          job = workflow.fetch("jobs").fetch(job_name)
          install_step = job.fetch("steps").find { |step| step["name"] == "Install PostgreSQL client" }

          expect(install_step.fetch("run")).to include("apt.postgresql.org/pub/repos/apt")
          expect(install_step.fetch("run")).to include("postgresql-client-16")
        end

        # @spec TOOLCHAIN-PIN-028
        it "uses an already-installed matching postgres client for #{job_name}" do
          job = workflow.fetch("jobs").fetch(job_name)
          install_step = job.fetch("steps").find { |step| step["name"] == "Install PostgreSQL client" }

          expect(install_step.fetch("run")).to include(
            "command -v psql",
            "psql --version | grep -Eq '^psql \\(PostgreSQL\\) 16\\.'"
          )
        end

        # A signing key that was downloaded but never verified leaves apt with
        # an unsigned repository, and every later apt-get update then fails
        # with "The repository ... is not signed" instead of a usable client.
        # @spec TOOLCHAIN-PIN-028
        it "verifies the PGDG signing key before trusting the repository for #{job_name}" do
          job = workflow.fetch("jobs").fetch(job_name)
          install_step = job.fetch("steps").find { |step| step["name"] == "Install PostgreSQL client" }
          run = install_step.fetch("run")

          expect(run).to include('gpg --batch --with-colons --show-keys')
          expect(run).to include('B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8')
          expect(run).to include('sudo rm -f /etc/apt/sources.list.d/pgdg.sources "$keyring"')
          expect(run).not_to include("| sudo tee /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc")
        end

        it "installs JavaScript dependencies with workspace-backed temp and cache directories for #{job_name}" do
          job = workflow.fetch("jobs").fetch(job_name)
          install_step = job.fetch("steps").find { |step| step["name"] == "Install JavaScript dependencies" }

          expect(install_step.fetch("run")).to include('mkdir -p "$TMPDIR" "$YARN_CACHE_FOLDER" "$XDG_CACHE_HOME"')
          expect(install_step.fetch("run")).to include("yarn install --frozen-lockfile", "bin/yarn-postinstall")
        end

        # @spec TEST-SUITE-045
        it "creates runner-backed temp and cache directories before tool setup for #{job_name}" do
          job = workflow.fetch("jobs").fetch(job_name)
          steps = job.fetch("steps")
          prepare_index = steps.index { |step| step["name"] == "Prepare workspace cache directories" }
          ruby_index = steps.index { |step| step["name"] == "Set up Ruby" }
          node_index = steps.index { |step| step["name"] == "Set up Node" }

          expect(prepare_index).not_to be_nil
          if expectations["runner_temp"]
            expect(job.fetch("env")).not_to have_key("TMPDIR")
          end
          expect(steps.fetch(prepare_index).fetch("run").lines.map(&:strip)).to eq(expected_cache_preparation(expectations))
          expect(prepare_index).to be < ruby_index
          expect(prepare_index).to be < node_index
        end

        it "bootstraps a schema-only test database for #{job_name}" do
          job = workflow.fetch("jobs").fetch(job_name)
          setup_step = job.fetch("steps").find { |step| step["name"] == "Set up database" }

          setup_command = setup_step.fetch("run")

          expect(setup_command).to include("bin/rails db:create db:schema:load")
          expect(setup_command).not_to include("db:migrate")
        end

        if expectations["retries_database_setup"]
          it "retries transient database setup failures for #{job_name}" do
            job = workflow.fetch("jobs").fetch(job_name)
            setup_step = job.fetch("steps").find { |step| step["name"] == "Set up database" }

            expect(setup_step.fetch("run")).to include("for attempt in 1 2 3")
          end
        end

        it "bootstraps required orchestration defaults after schema load for #{job_name}" do
          job = workflow.fetch("jobs").fetch(job_name)
          bootstrap_step = job.fetch("steps").find { |step| step["name"] == "Bootstrap test defaults" }

          expect(bootstrap_step.fetch("run")).to eq("bin/rails ci:bootstrap_test_defaults")
        end
      end

      if workflow_path == ".github/workflows/ci.yml"
        # @spec POSTGRESQL-PERSISTENCE-002
        it "keeps recovered shards on the same primary and cable connection flow" do
          env = workflow.fetch("jobs").fetch("shard-recovery").fetch("env")
          database_url = "postgres://paid_runtime:paid_runtime@localhost:5432/paid_test"

          expect(env).to include(
            "DATABASE_URL" => database_url,
            "CABLE_DATABASE_URL" => database_url
          )
        end

        # @spec POSTGRESQL-PERSISTENCE-002
        it "runs performance benchmarks with a tenant-safe application role" do
          job = workflow.fetch("jobs").fetch("performance")
          role_step = job.fetch("steps").find { |step| step["name"] == "Create application database role" }

          expect(role_step.fetch("run")).to include(
            "CREATE ROLE paid_runtime LOGIN CREATEDB NOSUPERUSER NOBYPASSRLS PASSWORD 'paid_runtime';"
          )
        end

        # @spec POSTGRESQL-PERSISTENCE-007
        it "replays this branch's migrations against the base schema in a dedicated CI job" do
          job = workflow.fetch("jobs").fetch("migrations")
          replay_step = job.fetch("steps").find { |step| step["name"] == "Replay migrations added on this branch" }

          expect(replay_step).not_to be_nil,
            "expected migrations job to include a 'Replay migrations added on this branch' step"
          expect(job.fetch("env")).to include(expected_ci_migrations_env)
          # bin/ci-migration-replay loads the base revision's db/schema.rb so only
          # this branch's migrations remain pending, runs them for real, and
          # verifies the resulting dump matches the committed schema.
          expect(replay_step.fetch("run")).to eq("bin/ci-migration-replay HEAD^")

          checkout_step = job.fetch("steps").find { |step| step["uses"]&.start_with?("actions/checkout@") }
          expect(checkout_step.fetch("with").fetch("fetch-depth")).to eq(2),
            "bin/ci-migration-replay needs HEAD^ available, so checkout must fetch at least depth 2"
        end
      end
    end
  end
end
