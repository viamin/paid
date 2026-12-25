# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppleVerification::ImageBuild::Smoke do # @spec APPLE-IMAGE-006
  let(:recipe) { AppleVerification::ImageBuild::Recipe.call }
  let(:digests) { [ "a" * 64, "a" * 64 ] }
  let(:facts) do
    {
      "macos_version" => "26.6.2",
      "macos_build" => "25G83",
      "xcode_version" => "27.2",
      "xcode_build" => "27B52",
      "sdk_version" => "27.2",
      "xcodegen_version" => "2.49.1",
      "executor_version" => "0.16.0",
      "simulator_runtimes" => "macOS 26.6.2"
    }
  end
  let(:shell) do
    digests = self.digests
    Class.new do
      define_method(:vm_dir_digest) { |_name| digests.shift }
    end.new
  end
  let(:runner) do
    facts = self.facts
    lambda do |_path, facts_file:|
      File.write(facts_file, facts.map { |key, value| "#{key}\t#{value}" }.join("\n") + "\n")
      "facts collected"
    end
  end

  it "binds the report to the committed recipe and the golden image digest" do
    report = described_class.call(recipe: recipe, shell: shell, runner: runner)

    expect(report.fetch("recipe_sha256")).to eq(recipe.sha256)
    expect(report.fetch("golden_digest")).to eq("sha256:#{'a' * 64}")
    expect(report.fetch("golden_digest_scheme")).to eq("vm_directory_tree")
  end

  it "records the observed toolchain facts" do
    report = described_class.call(recipe: recipe, shell: shell, runner: runner)

    expect(report.fetch("toolchain")).to include(
      "macos_version" => "26.6.2", "xcode_version" => "27.2", "sdk_versions" => [ "27.2" ],
      "executor_version" => "0.16.0", "xcodegen_version" => "2.49.1"
    )
  end

  it "records the provided and the unavailable capabilities" do
    report = described_class.call(recipe: recipe, shell: shell, runner: runner)

    expect(report.fetch("capabilities")).to match_array(recipe.capabilities.fetch("provided"))
    expect(report.fetch("missing_capabilities")).to match_array(recipe.capabilities.fetch("unavailable"))
  end

  it "passes the smoke when the golden image is unchanged" do
    report = described_class.call(recipe: recipe, shell: shell, runner: runner)

    expect(report.dig("smoke_test", "passed")).to be(true)
    expect(report.dig("smoke_test", "scenarios")).to include(
      hash_including("id" => "golden_image_unchanged", "status" => "passed")
    )
  end

  it "fails the smoke when the golden image changed" do
    digests.replace([ "a" * 64, "b" * 64 ])

    report = described_class.call(recipe: recipe, shell: shell, runner: runner)

    expect(report.dig("smoke_test", "passed")).to be(false)
    expect(report.dig("smoke_test", "scenarios")).to include(
      hash_including("id" => "golden_image_unchanged", "status" => "failed")
    )
  end

  it "fails the smoke when the image ships an unrelated simulator runtime" do
    facts["simulator_runtimes"] = "macOS 26.6.2,iOS 26.6"

    report = described_class.call(recipe: recipe, shell: shell, runner: runner)

    expect(report.dig("smoke_test", "passed")).to be(false)
    expect(report.dig("smoke_test", "scenarios")).to include(
      hash_including("id" => "capabilities_unavailable", "status" => "failed")
    )
  end

  it "refuses a generated-project operation the closed protocol does not admit" do
    report = described_class.call(recipe: recipe, shell: shell, runner: runner)

    expect(report.dig("smoke_test", "scenarios")).to include(
      hash_including("id" => "missing_capability_refused", "status" => "passed")
    )
  end
end
