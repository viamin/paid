# frozen_string_literal: true

require "rails_helper"
require "open3"
require "tmpdir"

# @spec APPLE-IMAGE-009
RSpec.describe "bin/apple-image-build" do # rubocop:disable RSpec/DescribeClass
  let(:script_path) { File.expand_path("../../bin/apple-image-build", __dir__) }

  it "lists the build modes and the operator inputs" do
    stdout, _stderr, status = run_build("--help")

    expect(status.exitstatus).to eq(0), -> { stdout }
    expect(stdout).to include("--validate", "--build", "--smoke", "--publish")
    expect(stdout).to include("APPLE_XCODE_ARTIFACT_PATH")
  end

  it "rejects a publication without an account and an executor URL" do
    _stdout, stderr, status = run_build("--publish")

    expect(status.exitstatus).to eq(2), -> { stderr }
    expect(stderr).to include("--publish requires --account and --executor-url")
  end

  it "reports the pinned inputs and the operator input the recipe still needs" do
    stdout, stderr, status = run_build("--validate")

    expect(status.exitstatus).to eq(3), -> { "#{stdout}\n#{stderr}" }
    expect(stdout).to include("Build recipe apple/worker/recipe.yaml is valid.")
    expect(stdout).to include("Xcode: 27.2 (27B52), SDK 27.2")
    expect(stdout).to include("Guest executor: tart-guest-agent 0.16.0")
    expect(stdout).to include("Registry: ghcr.io/viamin/apple-workers:macos-worker-27.2")
    expect(stderr).to include("record the approved Xcode artifact checksum")
  end

  def run_build(*args)
    Dir.mktmpdir("apple-image-build-spec") do |dir|
      Open3.capture3(
        {
          "BUNDLE_GEMFILE" => File.expand_path("../../Gemfile", __dir__),
          "PAID_SKIP_DATABASE_RUNTIME_ROLE_GUARD" => "true"
        },
        script_path, *args, chdir: dir
      )
    end
  end
end
