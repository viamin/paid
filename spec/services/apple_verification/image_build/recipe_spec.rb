# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppleVerification::ImageBuild::Recipe do # @spec APPLE-IMAGE-001
  let(:recipe) { described_class.call }

  it "accepts the committed build recipe" do
    expect(recipe.name).to eq("paid-macos-worker")
    expect(recipe.source.fetch("digest")).to eq("sha256:eeec54bfe1f076e27786c5d92b89187a05b1d109b5071eb2dcdf02d596e34640")
  end

  it "pins the builder, the disk, and the resource envelope" do
    expect(recipe.builder.dig("packer_plugin", "version")).to eq("1.21.0")
    expect(recipe.disk).to include("size_gib" => 80, "recovery_partition" => "relocate")
    expect(recipe.resources).to include("cpu_count" => 4, "memory_gib" => 8, "max_active_vms" => 1)
  end

  it "declares a macOS-only variant without unrelated tooling" do
    expect(recipe.variant).to include("id" => "macos-only", "platform" => "macos")
    expect(recipe.variant.fetch("extra_tools")).to be_empty
    expect(recipe.variant.fetch("simulator_runtimes")).to all(start_with("macOS "))
  end

  it "declares a dedicated non-admin guest account without host shares" do
    expect(recipe.guest_account).to include(
      "admin" => false, "apple_id" => false, "personal_data" => false,
      "host_credentials" => false, "persistent_secret_keychain" => false,
      "ready_gui_session" => true, "clipboard_sharing" => false
    )
    expect(recipe.guest_account.fetch("host_shares")).to be_empty
  end

  it "publishes to a private registry" do
    expect(recipe.registry).to include("public" => false)
    expect(recipe.registry.fetch("reference")).to eq("ghcr.io/viamin/apple-workers")
  end

  it "records the executor revision and the closed guest protocol version" do
    expect(recipe.guest_executor.fetch("version")).to eq("0.16.0")
    expect(recipe.guest_executor.fetch("protocol_version")).to eq(AppleVerification::GuestProtocol::VERSION)
  end

  describe "rejected inputs" do
    def validate(overrides)
      attributes = YAML.safe_load(File.read(described_class::DEFAULT_PATH), aliases: false).deep_stringify_keys
      overrides.each { |key, value| attributes[key] = value }
      described_class::Validator.new(attributes).validate!
    end

    it "rejects a source image that is not pinned by digest" do
      expect { validate("source" => { "image" => "ghcr.io/cirruslabs/macos-tahoe-vanilla:latest", "digest" => "sha256:#{'a' * 64}", "guest_macos_version" => "26.6.2", "guest_macos_build" => "25G83" }) }
        .to raise_error(described_class::InvalidRecipeError, /source image must be a registry reference without a tag/)
    end

    it "rejects a source image without an immutable digest" do
      expect { validate("source" => { "image" => "ghcr.io/cirruslabs/macos-tahoe-vanilla", "digest" => "latest", "guest_macos_version" => "26.6.2", "guest_macos_build" => "25G83" }) }
        .to raise_error(described_class::InvalidRecipeError, /source digest must be an immutable sha256 digest/)
    end

    it "rejects a build that deletes the recovery partition" do
      expect { validate("disk" => { "size_gib" => 80, "recovery_partition" => "delete" }) }
        .to raise_error(described_class::InvalidRecipeError, /disk recovery partition must be kept or relocated/)
    end

    it "rejects a toolchain artifact that is not pinned by digest" do
      attributes = YAML.safe_load(File.read(described_class::DEFAULT_PATH), aliases: false).deep_stringify_keys
      attributes["toolchain"]["xcodegen"]["artifact"]["sha256"] = "latest"

      expect { described_class::Validator.new(attributes).validate! }
        .to raise_error(described_class::InvalidRecipeError, /xcodegen artifact must be pinned by digest/)
    end

    it "rejects a public registry" do
      expect { validate("registry" => { "reference" => "ghcr.io/viamin/apple-workers", "tag" => "macos-worker-27.2", "public" => true }) }
        .to raise_error(described_class::InvalidRecipeError, /registry must be private/)
    end

    it "rejects a variant that ships unrelated simulator runtimes" do
      attributes = YAML.safe_load(File.read(described_class::DEFAULT_PATH), aliases: false).deep_stringify_keys
      attributes["variant"]["simulator_runtimes"] = [ "macOS 26.6.2", "iOS 26.6" ]

      expect { described_class::Validator.new(attributes).validate! }
        .to raise_error(described_class::InvalidRecipeError, /variant must not ship unrelated simulator runtimes/)
    end

    it "rejects a guest account that shares host paths or the host clipboard" do
      attributes = YAML.safe_load(File.read(described_class::DEFAULT_PATH), aliases: false).deep_stringify_keys
      attributes["guest_account"]["host_shares"] = [ "/Users/operator/projects" ]
      attributes["guest_account"]["clipboard_sharing"] = true

      expect { described_class::Validator.new(attributes).validate! }
        .to raise_error(described_class::InvalidRecipeError, /guest account clipboard_sharing must be false/)
    end

    it "rejects a build that would prune below the runtime admission minimum" do
      expect { validate("capacity" => { "min_free_disk_gib_before_build" => 160, "download_gib" => 25, "min_free_disk_gib_after_build" => 10 }) }
        .to raise_error(described_class::InvalidRecipeError, /capacity must preserve the 60 GiB runtime admission minimum/)
    end
  end

  describe "operator inputs" do # @spec APPLE-IMAGE-002
    it "reports the unrecorded Xcode artifact checksum as a gap instead of an error" do
      expect(recipe.gaps).to include(/record the approved Xcode artifact checksum/)
      expect(recipe).not_to be_complete
    end

    it "completes once the operator records the approved Xcode artifact checksum" do
      attributes = YAML.safe_load(File.read(described_class::DEFAULT_PATH), aliases: false).deep_stringify_keys
      attributes["toolchain"]["xcode"]["artifact"]["sha256"] = "sha256:#{'b' * 64}"
      validator = described_class::Validator.new(attributes)

      validator.validate!

      expect(validator.gaps).to be_empty
    end
  end
end
