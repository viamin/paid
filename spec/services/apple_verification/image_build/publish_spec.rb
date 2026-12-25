# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppleVerification::ImageBuild::Publish do # @spec APPLE-IMAGE-007, APPLE-IMAGE-008
  let(:recipe) { AppleVerification::ImageBuild::Recipe.call }
  let(:account) { create(:account) }
  let(:identity) do
    AppleVerification::ImageBuild::RegistryIdentity::Identity.new(
      reference: recipe.registry.fetch("reference"), tag: recipe.registry.fetch("tag"), digest: "sha256:#{'d' * 64}"
    )
  end
  let(:report) do
    {
      "recipe_sha256" => recipe.sha256,
      "golden_vm" => recipe.name,
      "golden_digest" => "sha256:#{'c' * 64}",
      "golden_digest_scheme" => "vm_directory_tree",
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
  let(:commands) { [] }
  let(:runner) { ->(*argv) { commands << argv; "pushed" } }

  it "pushes the golden image to the approved registry and records the image" do
    image = described_class.call(
      account: account, recipe: recipe, report: report,
      guest_executor_url: "https://executor.example.test/v1/jobs", identity: identity, runner: runner
    )

    expect(commands).to eq([ [ "tart", "push", "paid-macos-worker", "ghcr.io/viamin/apple-workers:macos-worker-27.2" ] ])
    expect(image).to be_persisted
    expect(image.status).to eq("candidate")
    expect(image.provenance).to include("registry_digest" => "sha256:#{'d' * 64}", "registry_digest_scheme" => "oci_manifest")
    expect(image.provenance).to include("image_digest_scheme" => "vm_directory_tree")
  end
end
