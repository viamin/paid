# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppleVerification::ImageBuild::Publication do # @spec APPLE-IMAGE-007
  let(:recipe) { AppleVerification::ImageBuild::Recipe.call }
  let(:account) { create(:account) }
  let(:report) do
    {
      "recipe_sha256" => recipe.sha256,
      "golden_vm" => recipe.name,
      "golden_digest" => "sha256:#{'c' * 64}",
      "golden_digest_scheme" => "vm_directory_tree",
      "registry" => {
        "reference" => recipe.registry.fetch("reference"),
        "tag" => recipe.registry.fetch("tag"),
        "digest" => "sha256:#{'d' * 64}",
        "digest_scheme" => "oci_manifest"
      },
      "toolchain" => {
        "macos_version" => recipe.source.fetch("guest_macos_version"),
        "macos_build" => recipe.source.fetch("guest_macos_build"),
        "xcode_version" => recipe.xcode.fetch("version"),
        "xcode_build" => recipe.xcode.fetch("build"),
        "sdk_versions" => [ recipe.xcode.fetch("sdk_version") ],
        "simulator_runtimes" => recipe.variant.fetch("simulator_runtimes"),
        "executor_version" => recipe.guest_executor.fetch("version"),
        "xcodegen_version" => recipe.xcodegen.fetch("version")
      },
      "capabilities" => recipe.capabilities.fetch("provided"),
      "missing_capabilities" => recipe.capabilities.fetch("unavailable"),
      "smoke_test" => { "passed" => true, "scenarios" => [] }
    }
  end

  it "records the published image as a candidate with the recorded facts" do
    image = described_class.call(
      account: account, recipe: recipe, report: report, guest_executor_url: "https://executor.example.test/v1/jobs"
    )

    expect(image).to be_persisted
    expect(image.status).to eq("candidate")
    expect(image.digest).to eq("sha256:#{'c' * 64}")
    expect(image.toolchain).to include("xcode_version" => "27.2", "executor_version" => "0.16.0")
    expect(image.resources).to include("cpu_count" => 4, "memory_gib" => 8, "disk_gib" => 80)
  end

  it "binds the registry artifact identity under its own digest scheme" do
    image = described_class.call(
      account: account, recipe: recipe, report: report, guest_executor_url: "https://executor.example.test/v1/jobs"
    )

    expect(image.provenance).to include(
      "registry" => "ghcr.io/viamin/apple-workers",
      "registry_digest" => "sha256:#{'d' * 64}",
      "registry_digest_scheme" => "oci_manifest",
      "image_digest_scheme" => "vm_directory_tree"
    )
    expect(image.provenance.fetch("recipe_sha256")).to eq(recipe.sha256)
  end

  it "refuses a report whose image digest uses the registry scheme" do
    report["golden_digest_scheme"] = "oci_manifest"

    expect {
      described_class.call(account: account, recipe: recipe, report: report, guest_executor_url: "https://executor.example.test/v1/jobs")
    }.to raise_error(described_class::InvalidPublicationError, /image digest must use the vm_directory_tree scheme/)
  end

  it "refuses a report that claims a capability the image does not provide" do
    report["capabilities"] = recipe.capabilities.fetch("provided") + [ "ios_simulator" ]

    expect {
      described_class.call(account: account, recipe: recipe, report: report, guest_executor_url: "https://executor.example.test/v1/jobs")
    }.to raise_error(described_class::InvalidPublicationError, /claims capabilities the image does not provide/)
  end

  it "refuses a report that does not record the unavailable capabilities" do
    report["missing_capabilities"] = []

    expect {
      described_class.call(account: account, recipe: recipe, report: report, guest_executor_url: "https://executor.example.test/v1/jobs")
    }.to raise_error(described_class::InvalidPublicationError, /does not report the unavailable capabilities/)
  end

  it "refuses a report that was produced from a different recipe" do
    report["recipe_sha256"] = "0" * 64

    expect {
      described_class.call(account: account, recipe: recipe, report: report, guest_executor_url: "https://executor.example.test/v1/jobs")
    }.to raise_error(described_class::InvalidPublicationError, /does not match the committed build recipe/)
  end

  it "refuses a report whose toolchain drifted from the recipe" do
    report["toolchain"]["xcode_version"] = "26.6"

    expect {
      described_class.call(account: account, recipe: recipe, report: report, guest_executor_url: "https://executor.example.test/v1/jobs")
    }.to raise_error(described_class::InvalidPublicationError, /toolchain does not match the recipe/)
  end

  it "refuses a report whose smoke test did not pass" do
    report["smoke_test"] = { "passed" => false, "scenarios" => [] }

    expect {
      described_class.call(account: account, recipe: recipe, report: report, guest_executor_url: "https://executor.example.test/v1/jobs")
    }.to raise_error(described_class::InvalidPublicationError, /only a smoke-tested build report can be published/)
  end

  it "refuses a guest executor URL that carries credentials" do
    expect {
      described_class.call(account: account, recipe: recipe, report: report, guest_executor_url: "https://user:secret@executor.example.test/v1/jobs")
    }.to raise_error(described_class::InvalidPublicationError, /credential-free HTTPS URL/)
  end

  it "refuses a report that publishes to an unapproved registry" do
    report["registry"]["reference"] = "ghcr.io/paid/somewhere-else"

    expect {
      described_class.call(account: account, recipe: recipe, report: report, guest_executor_url: "https://executor.example.test/v1/jobs")
    }.to raise_error(described_class::InvalidPublicationError, /registry or tag the recipe does not approve/)
  end
end
