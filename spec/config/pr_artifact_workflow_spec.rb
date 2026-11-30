# frozen_string_literal: true

require "spec_helper"
require "psych"
require "pathname"
require "open3"
require "tmpdir"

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
end
