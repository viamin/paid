# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppleVerification::ImageBuild::Template do # @spec APPLE-IMAGE-003
  let(:recipe) { AppleVerification::ImageBuild::Recipe.call }
  let(:rendered) { described_class.call(recipe: recipe) }

  it "matches the committed Packer template" do
    committed = Rails.root.join(described_class::DEFAULT_PATH).read

    expect(committed).to eq(rendered)
  end

  it "pins the source image, the plugin, the disk, and the resource envelope" do
    expect(rendered).to include("ghcr.io/cirruslabs/macos-tahoe-vanilla@sha256:eeec54bfe1f076e27786c5d92b89187a05b1d109b5071eb2dcdf02d596e34640")
    expect(rendered).to include('version = "1.21.0"', 'source  = "github.com/cirruslabs/tart"')
    expect(rendered).to include("disk_size_gb       = 80", 'recovery_partition = "relocate"')
    expect(rendered).to include("cpu_count          = 4", "memory_gb          = 8")
  end

  it "provides every provisioning script it names" do
    described_class::PROVISION_SCRIPTS.each do |script|
      path = Rails.root.join("apple/worker/provision", script)

      expect(path).to exist
      expect(path).to be_executable
    end
  end

  it "hands the pinned values to the guest as environment variables" do
    expect(rendered).to include("XCODE_VERSION=27.2", "XCODE_BUILD=27B52", "XCODE_SDK_VERSION=27.2")
    expect(rendered).to include("XCODEGEN_VERSION=2.49.1")
    expect(rendered).to include("GUEST_EXECUTOR_VERSION=0.16.0")
    expect(rendered).to include("GUEST_EXECUTOR_PROTOCOL_VERSION=#{AppleVerification::GuestProtocol::VERSION}")
    expect(rendered).to include("RECOVERY_PARTITION=relocate")
  end

  it "records the recipe digest the image was built from" do
    expect(rendered).to include("RECIPE_SHA256=#{recipe.sha256}")
  end

  describe "the committed provisioning" do # @spec APPLE-IMAGE-004
    let(:root) { Rails.root.join("apple/worker/provision") }

    def script(name)
      root.join(name).read
    end

    it "verifies every downloaded artifact against the pinned digest" do
      expect(script("00-verify-inputs.sh")).to include("shasum -a 256", "$XCODE_ARTIFACT_SHA256")
      expect(script("20-install-xcodegen.sh")).to include("shasum -a 256 -c -", "$XCODEGEN_SHA256")
      expect(script("30-install-guest-executor.sh")).to include("shasum -a 256 -c -", "$GUEST_EXECUTOR_SHA256")
    end

    it "installs the guest executor with the RPC component only" do
      provisioning = script("30-install-guest-executor.sh")

      expect(provisioning).to include("<string>--run-rpc</string>")
      expect(provisioning.scan(%r{<string>--run-[a-z]+</string>}).uniq).to eq([ "<string>--run-rpc</string>" ])
    end

    it "records the installed executor revision" do
      expect(script("30-install-guest-executor.sh")).to include("paid-guest-executor.version", "$GUEST_EXECUTOR_VERSION")
    end

    it "creates a dedicated non-admin account without an Apple ID" do
      provisioning = script("40-configure-guest-account.sh")

      expect(provisioning).to include("sysadminctl -addUser", "GUEST_ACCOUNT_NAME")
      expect(provisioning).to include("must not be a member of the admin group")
      expect(provisioning).to include("linked to an Apple ID")
    end

    it "disables the guest services that would reach the host" do
      provisioning = script("40-configure-guest-account.sh")

      expect(provisioning).to include("com.apple.screensharing", "com.apple.remoted", "com.apple.smbd")
    end

    it "removes project state, build output, credentials, and the host's SSH access" do
      provisioning = script("50-sanitize-image.sh")

      expect(provisioning).to include("-setremotelogin off")
      expect(provisioning).to include("SANITIZER_HOME_PATHS", "SANITIZER_PATHS")
      expect(provisioning).to include("a project checkout is still present", "a credential file is still present")
    end
  end
end
