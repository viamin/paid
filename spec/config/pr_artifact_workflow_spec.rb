# frozen_string_literal: true

require "spec_helper"
require "psych"
require "pathname"
require "open3"
require "tmpdir"
require "fileutils"

class PrArtifactWorkflow < Pathname; end

RSpec.describe PrArtifactWorkflow, :no_db do
  let(:workflow) do
    Psych.safe_load_file(File.expand_path("../../.github/workflows/pr-artifact-check.yml", __dir__), aliases: true)
  end
  let(:script) do
    workflow.fetch("jobs").fetch("check-artifacts").fetch("steps")
      .find { |step| step["name"] == "Check Gemfile.lock bundler version consistency" }.fetch("run")
  end

  def check_lock(checksum: nil, version: "4.0.14")
    Dir.mktmpdir("bundler-lock-check") do |directory|
      lines = [ "CHECKSUMS" ]
      lines << "  bundler (#{checksum}) sha256=#{'a' * 64}" if checksum
      lines.concat([ "", "BUNDLED WITH", "  #{version}" ]) if version
      File.write(File.join(directory, "Gemfile.lock"), lines.join("\n") + "\n")

      Open3.capture2e("bash", "-e", "-o", "pipefail", "-c", script, chdir: directory)
    end
  end

  # @spec TOOLCHAIN-PIN-004
  it "accepts an absent optional Bundler checksum under the workflow's strict shell" do
    output, status = check_lock

    expect(status).to be_success, output
    expect(output).to include("no CHECKSUMS bundler entry")
  end

  # @spec TOOLCHAIN-PIN-004
  it "accepts matching Bundler versions" do
    output, status = check_lock(checksum: "4.0.14")

    expect(status).to be_success, output
    expect(output).to include("bundler versions match: 4.0.14")
  end

  # @spec TOOLCHAIN-PIN-004
  it "rejects a checksum version that differs from BUNDLED WITH" do
    output, status = check_lock(checksum: "4.0.13")

    expect(status).not_to be_success
    expect(output).to include("bundler version mismatch")
  end

  # @spec TOOLCHAIN-PIN-004
  it "requires the declared Bundler version" do
    output, status = check_lock(checksum: "4.0.14", version: nil)

    expect(status).not_to be_success
    expect(output).to include("Could not read BUNDLED WITH")
  end

  def artifact_check(base_files: 0, added: [ "feature.rb" ], deleted: [], missing_base: false, head_sha: nil)
    artifact_script = workflow.fetch("jobs").fetch("check-artifacts").fetch("steps")
      .find { |step| step["name"] == "Check for artifact files in PR diff" }.fetch("run")
    Dir.mktmpdir("pr-artifact-check") do |directory|
      git = lambda do |*arguments|
        output, status = Open3.capture2e("git", *arguments, chdir: directory)
        raise output unless status.success?

        output.strip
      end
      write_file = lambda do |name|
        path = File.join(directory, name)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "fixture\n")
      end
      git.call("init", "--initial-branch=main")
      git.call("config", "commit.gpgsign", "false")
      git.call("config", "user.name", "Artifact fixture")
      git.call("config", "user.email", "artifact@example.invalid")
      write_file.call("README.md")
      git.call("add", "--", "README.md")
      git.call("commit", "-m", "initial")
      recorded_base = git.call("rev-parse", "HEAD")
      accepted = Array.new(base_files) { |number| "accepted/file-#{number}.rb" }
      accepted.each { |name| write_file.call(name) }
      deleted.each { |name| write_file.call(name) }
      base_paths = accepted + deleted
      git.call("add", "--", *base_paths) if base_paths.any?
      git.call("commit", "--allow-empty", "-m", "accepted main")
      git.call("update-ref", "refs/remotes/origin/main", git.call("rev-parse", "HEAD")) unless missing_base
      git.call("switch", "-c", "feature")
      added.each { |name| write_file.call(name) }
      deleted.each { |name| File.delete(File.join(directory, name)) }
      changed_paths = added + deleted
      git.call("add", "--", *changed_paths) if changed_paths.any?
      git.call("commit", "--allow-empty", "-m", "candidate")
      env = { "BASE_SHA" => recorded_base, "BASE_REF" => "main",
              "HEAD_SHA" => head_sha || git.call("rev-parse", "HEAD"), "PR_NUMBER" => "5650", "MAX_DIFF_FILES" => "500" }
      Open3.capture2e(env, "bash", "-e", "-o", "pipefail", "-c", artifact_script, chdir: directory)
    end
  end

  # @spec STAGED-CI-011
  it "excludes accepted main imports when the recorded PR base is stale" do
    output, status = artifact_check(base_files: 501)

    expect(status).to be_success, output
    expect(output).to include("PR changes 1 files", "PR is clean")
  end

  # @spec STAGED-CI-011
  it "rejects an unavailable fetched base instead of trusting the recorded base" do
    output, status = artifact_check(missing_base: true)

    expect(status).not_to be_success
    expect(output).to include("base reference")
  end

  # @spec STAGED-CI-011
  it "retains the limit for actual candidate changes" do
    output, status = artifact_check(added: Array.new(501) { |number| "feature/file-#{number}.rb" })

    expect(status).not_to be_success
    expect(output).to include("limit: 500")
  end

  # @spec STAGED-CI-011
  it "rejects newly added forbidden artifacts" do
    output, status = artifact_check(added: [ ".cache/generated.txt" ])

    expect(status).not_to be_success
    expect(output).to include("forbidden artifact directories")
  end

  # @spec STAGED-CI-011
  it "rejects newly added binary artifacts" do
    output, status = artifact_check(added: [ "generated/native.so" ])

    expect(status).not_to be_success
    expect(output).to include("binary artifact files")
  end

  # @spec STAGED-CI-011
  it "allows removal of an artifact already present on the base" do
    output, status = artifact_check(added: [], deleted: [ ".cache/old.txt" ])

    expect(status).to be_success, output
    expect(output).to include("No diff files found")
  end

  # @spec STAGED-CI-011
  it "rejects an unavailable exact head object" do
    output, status = artifact_check(head_sha: "f" * 40)

    expect(status).not_to be_success
    expect(output).to match(/head|diff/i)
  end
end
