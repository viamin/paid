# frozen_string_literal: true

require "rails_helper"
require "psych"
require "tmpdir"
require "open3"
require "fileutils"

class MutationWorkflowFile < Pathname
end

RSpec.describe MutationWorkflowFile, :no_db do
  subject(:workflow) { Psych.safe_load_file(Rails.root.join(".github/workflows/mutation.yml"), aliases: true) }

  let(:scope_script) { workflow.fetch("jobs").fetch("scope").fetch("steps").find { |step| step["id"] == "changes" }.fetch("run") }

  # @spec MUTATION-CI-001 MUTATION-CI-002 STAGED-CI-005
  it "retains a gate for unrelated ready PRs without allocating mutation services" do
    events = workflow.fetch(true)
    expect(events.fetch("pull_request")).not_to have_key("paths")
    expect(events.fetch("pull_request").fetch("types")).to include("ready_for_review")
    expect(events.fetch("schedule")).to eq([ { "cron" => "17 9 * * *" } ])
    jobs = workflow.fetch("jobs")
    expect(jobs.fetch("scope")).not_to have_key("services")
    expect(jobs.fetch("scope").fetch("if")).to include("draft == false")
    expect(jobs.fetch("incremental").fetch("needs")).to eq("scope")
    expect(jobs.fetch("incremental").fetch("if")).to include("needs.scope.outputs.relevant == 'true'")
    expect(jobs.fetch("full").fetch("if")).to eq("github.event_name == 'schedule'")
  end

  # @spec MUTATION-CI-001
  {
    "app/services/tenant_context.rb" => true,
    "app/models/account.rb" => true,
    "spec/services/prompts/build_for_issue_spec.rb" => true,
    "spec/fixtures/input.json" => true,
    "spec/support/shared.rb" => true,
    "config/initializers/example.rb" => true,
    "lib/shared.rb" => true,
    "db/schema.rb" => true,
    "Gemfile.lock" => true,
    ".mutant.yml" => true,
    "bin/rspec" => true,
    ".github/workflows/mutation.yml" => true,
    "docs/guide.md" => false,
    "app/assets/stylesheets/example.css" => false,
    "app/javascript/example.js" => false
  }.each do |path, expected|
    it "classifies mutation inputs for #{path}" do
      output, success = classify(path)
      expect(success).to be(true)
      expect(output).to eq("relevant=#{expected}\n")
    end
  end

  # @spec MUTATION-CI-003
  it "selects the definition file of every configured mutation subject" do
    subjects = Psych.safe_load_file(Rails.root.join(".mutant.yml")).fetch("matcher").fetch("subjects")
    subjects.each do |subject|
      source_path = subject_source_path(subject)
      output, success = classify(source_path)
      expect(success).to be(true)
      expect(output).to eq("relevant=true\n"), "#{subject} mutates #{source_path}, which scope must cover"
    end
  end

  # @spec MUTATION-CI-004
  it "does not report unrelated inputs when diff collection fails" do
    output, success = classify("docs/guide.md", fail_diff: true)
    expect(success).to be(false)
    expect(output).to be_empty
  end

  # @spec MUTATION-CI-004
  it "treats unusual filenames as data" do
    output, success = classify("docs/$(touch unexpected)\napp/services/example.rb")
    expect(success).to be(true)
    expect(output).to eq("relevant=false\n")
  end

  # @spec MUTATION-CI-004
  it "includes the deleted source side of a real Git rename" do
    Dir.mktmpdir do |directory|
      git = lambda do |*args|
        out, error, status = Open3.capture3("git", "-C", directory, *args)
        expect(status.success?).to be(true), error
        out.strip
      end
      FileUtils.mkdir_p(%w[app docs].map { |path| File.join(directory, path) })
      File.write(File.join(directory, "app/source.rb"), "# source\n")
      git.call("init", "-q")
      git.call("add", "--", "app/source.rb")
      git.call("-c", "user.name=CI", "-c", "user.email=ci@example.test", "commit", "-qm", "base")
      base = git.call("rev-parse", "HEAD")
      git.call("mv", "app/source.rb", "docs/archive.md")
      git.call("-c", "user.name=CI", "-c", "user.email=ci@example.test", "commit", "-qm", "rename")
      output = File.join(directory, "output")
      env = { "BASE_SHA" => base, "HEAD_SHA" => "HEAD", "GITHUB_OUTPUT" => output }
      _out, error, status = Open3.capture3(env, "bash", "-e", "-o", "pipefail", "-c", scope_script, chdir: directory)
      expect(status.success?).to be(true), error
      expect(File.read(output)).to eq("relevant=true\n")
    end
  end

  # @spec MUTATION-CI-004
  it "requires scope evidence before accepting a skipped incremental job" do
    jobs = workflow.fetch("jobs")
    expect(jobs.fetch("ready-validation").fetch("needs")).to include("scope", "incremental")
    script = jobs.fetch("ready-validation").fetch("steps").first.fetch("run")
    [
      [ "success", "true", "success", true ],
      [ "success", "true", "skipped", false ],
      [ "success", "false", "skipped", true ],
      [ "failure", "false", "skipped", false ],
      [ "skipped", "", "skipped", false ],
      [ "success", "", "skipped", false ]
    ].each do |scope, relevant, result, expected|
      env = { "SCOPE_RESULT" => scope, "RELEVANT" => relevant, "RESULT" => result }
      _out, _err, status = Open3.capture3(env, "bash", "-e", "-c", script)
      expect(status.success?).to eq(expected)
    end
  end

  # @spec POSTGRESQL-PERSISTENCE-002
  it "uses a restricted application role before preparing each mutation database" do
    expect(workflow.fetch("env")).to include(
      "DATABASE_URL" => "postgres://paid:paid@localhost:5432/paid_test",
      "DB_USERNAME" => "paid",
      "DB_PASSWORD" => "paid"
    )

    %w[incremental full].each do |job_name|
      steps = workflow.fetch("jobs").fetch(job_name).fetch("steps")
      client_install_index = steps.index { |step| step["name"] == "Install PostgreSQL client" }
      role_creation_index = steps.index { |step| step["name"] == "Create application database role" }
      database_prepare_index = steps.index { |step| step["name"] == "Prepare database" }

      expect(client_install_index).to be < role_creation_index
      expect(role_creation_index).to be < database_prepare_index
      expect(steps.fetch(role_creation_index).fetch("run")).to include("ALTER ROLE paid CREATEDB CREATEROLE NOSUPERUSER NOBYPASSRLS;")
    end
  end

  # @spec TOOLCHAIN-PIN-028
  it "uses resilient PostgreSQL client setup for each mutation database" do
    %w[incremental full].each do |job_name|
      steps = workflow.fetch("jobs").fetch(job_name).fetch("steps")
      install = steps.find { |step| step["name"] == "Install PostgreSQL client" }.fetch("run")

      expect(install).to include(
        "command -v psql",
        "psql --version | grep -Eq '^psql \\(PostgreSQL\\) 16\\.'",
        "packages.microsoft.com",
        "apt_with_retry install -y postgresql-client-16"
      )
    end
  end


  private

  def classify(path, fail_diff: false)
    Dir.mktmpdir do |directory|
      git = File.join(directory, "git")
      File.write(git, <<~'BASH')
        #!/usr/bin/env bash
        [ "$1" = diff ] || exit 1
        [ "$FAIL_DIFF" != true ] || exit 1
        printf '%s\0' "$MOCK_PATH"
      BASH
      File.chmod(0o755, git)
      output = File.join(directory, "output")
      env = { "PATH" => "#{directory}:#{ENV.fetch('PATH')}", "MOCK_PATH" => path,
              "FAIL_DIFF" => fail_diff.to_s, "BASE_SHA" => "base", "HEAD_SHA" => "head", "GITHUB_OUTPUT" => output }
      _out, _err, status = Open3.capture3(env, "bash", "-e", "-o", "pipefail", "-c", scope_script)
      [ File.exist?(output) ? File.read(output) : "", status.success? ]
    end
  end

  # Resolve definitions so moving or adding a subject cannot evade scope checks.
  def subject_source_path(subject)
    owner_name, method_name = subject.split(/[.#]/, 2)
    owner = owner_name.constantize
    definition = subject.include?("#") ? owner.instance_method(method_name) : owner.method(method_name)
    location = definition.source_location
    expect(location).to be_present, "#{subject} must resolve to a Ruby source file"

    Pathname.new(location.first).relative_path_from(Rails.root).to_s
  end
end
