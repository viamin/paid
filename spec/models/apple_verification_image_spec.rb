# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppleVerificationImage, type: :model do # @spec APPLE-VERIFY-001, APPLE-VERIFY-002
  subject(:image) { build(:apple_verification_image) }

  it "records the immutable toolchain, capacity, network, GUI, and smoke-test facts" do
    expect(image).to be_valid
    expect(image.toolchain).to include("macos_version" => "26.6.2", "xcode_version" => "26.6", "xcodegen_version" => "2.42.0")
    expect(image.resources).to include("cpu_count" => 4, "memory_gib" => 8, "disk_gib" => 100)
    expect(image.gui_account).to include("admin" => false, "apple_id" => false, "persistent_secret_keychain" => false)
  end

  it "requires the image to pin the xcodegen version" do # @spec APPLE-VERIFY-006
    image.toolchain.delete("xcodegen_version")

    expect(image).not_to be_valid
    expect(image.errors[:toolchain]).to include("must pin the XcodeGen version")
  end

  it "reports malformed toolchain values as validation errors" do # @spec APPLE-VERIFY-006
    [ nil, "not an object" ].each do |toolchain|
      image.toolchain = toolchain

      expect(image).not_to be_valid
      expect(image.errors[:toolchain]).to include("must record all macOS, Xcode, SDK, runtime, and executor facts")
    end
  end

  it "preserves lifecycle updates for images published before XcodeGen support" do
    image = create(:apple_verification_image, :active)
    image.update_column(:toolchain, image.toolchain.except("xcodegen_version"))

    retirement_at = 2.weeks.from_now
    expect { image.deprecate!(reason: "Xcode successor", retirement_at: retirement_at) }
      .to change { image.reload.status }.from("active").to("deprecated")

    travel_to(retirement_at + 1.second) do
      expect { image.retire!(reason: "migration complete") }
        .to change { image.reload.status }.from("deprecated").to("retired")
    end

    revoked = create(:apple_verification_image, :active)
    revoked.update_column(:toolchain, revoked.toolchain.except("xcodegen_version"))

    expect { revoked.revoke!(reason: "security incident") }
      .to change { revoked.reload.status }.from("active").to("revoked")
  end

  it "requires immutable credential-free HTTPS guest-executor provenance" do
    [ nil, "https://executor.example/v1/jobs?access_token=secret", "https://executor.example/v1/jobs#access_token=secret" ].each do |url|
      image.provenance["guest_executor_url"] = url

      expect(image).not_to be_valid
      expect(image.errors[:provenance]).to include("must include a credential-free HTTPS guest executor URL")
    end
  end

  it "requires every dedicated guest-account isolation assertion" do
    image.gui_account["persistent_secret_keychain"] = true

    expect(image).not_to be_valid
    expect(image.errors[:gui_account]).to include("must declare a non-admin account without Apple ID, personal data, host credentials, or a persistent secret-bearing keychain")
  end

  it "keeps image identity and recorded capability facts immutable" do
    image = create(:apple_verification_image)
    image.toolchain["xcode_version"] = "27.0"

    expect(image).not_to be_valid
    expect(image.errors[:base]).to include("Apple verification image facts are immutable after publication")
  end

  it "promotes only smoke-tested candidates and exposes only active images as schedulable" do
    image = create(:apple_verification_image, smoke_test: { "passed" => true })

    expect { image.promote! }.to change { image.reload.status }.from("candidate").to("active")
    expect(image).to be_schedulable
    expect(described_class.schedulable).to contain_exactly(image)
  end

  it "refuses to promote an image with a failed smoke test" do
    image = create(:apple_verification_image, smoke_test: { "passed" => false })

    expect { image.promote! }.to raise_error(AppleVerificationImage::SmokeTestRequiredError)
  end

  it "allows a candidate to record a successful smoke-test retry before promotion" do
    image = create(:apple_verification_image, smoke_test: { "passed" => false })

    expect(image.update(smoke_test: { "passed" => true, "completed_at" => Time.current.iso8601 })).to be(true)
    expect { image.promote! }.to change { image.reload.status }.from("candidate").to("active")
  end

  it "freezes the smoke-test result after promotion" do
    image = create(:apple_verification_image, :active)

    expect(image.update(smoke_test: { "passed" => false, "completed_at" => Time.current.iso8601 })).to be(false)
    expect(image.errors[:base]).to include("Apple verification image facts are immutable after publication")
  end

  it "enforces promotion requirements for direct status updates" do
    image = create(:apple_verification_image, smoke_test: { "passed" => false })

    expect(image.update(status: "active")).to be(false)
    expect(image.errors[:smoke_test]).to include("must have passed before promotion")
    expect(image.errors[:promoted_at]).to include("is required when active")
    expect(image.reload).not_to be_schedulable
  end

  it "enforces deprecation and revocation audit timestamps for direct status updates" do
    deprecated_image = create(:apple_verification_image, :active)
    expect(deprecated_image.update(status: "deprecated", deprecation_reason: "Xcode successor", retirement_at: 2.weeks.from_now)).to be(false)
    expect(deprecated_image.errors[:deprecated_at]).to include("is required when deprecated")

    revoked_image = create(:apple_verification_image, :active)
    expect(revoked_image.update(status: "revoked", revocation_reason: "security incident")).to be(false)
    expect(revoked_image.errors[:revoked_at]).to include("is required when revoked")
  end

  it "requires a future retirement time when deprecating an image" do
    image = create(:apple_verification_image, :active)

    expect { image.deprecate!(reason: "Xcode successor", retirement_at: 1.second.ago) }
      .to raise_error(ArgumentError, "retirement time must be in the future")

    expect(image.update(
      status: "deprecated",
      deprecation_reason: "Xcode successor",
      deprecated_at: Time.current,
      retirement_at: 1.second.ago
    )).to be(false)
    expect(image.errors[:retirement_at]).to include("must be in the future when deprecated")
    expect(image.reload).to be_active
  end

  it "rejects a direct status update to retired before the scheduled retirement deadline" do
    image = create(:apple_verification_image, :active)
    image.deprecate!(reason: "Xcode successor", retirement_at: 2.weeks.from_now)

    expect(image.update(status: "retired", deprecation_reason: "migration complete")).to be(false)
    expect(image.errors[:retirement_at]).to include("must have passed before the image can be retired")
    expect(image.reload).to be_deprecated
  end

  it "allows only the documented lifecycle transitions" do
    image = create(:apple_verification_image)

    expect(image.update(status: "deprecated")).to be(false)
    expect(image.errors[:status]).to include("cannot transition from candidate to deprecated")
  end

  it "makes lifecycle operations idempotent" do
    image = create(:apple_verification_image, smoke_test: { "passed" => true })

    image.promote!
    promoted_at = image.promoted_at
    expect(image.promote!).to equal(image)
    expect(image.reload.promoted_at).to eq(promoted_at)

    image.deprecate!(reason: "Xcode successor", retirement_at: 2.weeks.from_now)
    deprecated_at = image.deprecated_at
    expect(image.deprecate!(reason: "ignored retry", retirement_at: 3.weeks.from_now)).to equal(image)
    expect(image.reload.deprecated_at).to eq(deprecated_at)

    travel_to(3.weeks.from_now) do
      image.retire!(reason: "migration complete")
      retired_at = image.retirement_at
      expect(image.retire!(reason: "ignored retry")).to equal(image)
      expect(image.reload.retirement_at).to eq(retired_at)
    end
  end

  it "refuses to retire before the scheduled retirement time and preserves the scheduled deadline" do
    image = create(:apple_verification_image, :active)
    retirement_at = 2.weeks.from_now
    image.deprecate!(reason: "Xcode successor", retirement_at: retirement_at)

    expect { image.retire!(reason: "too early") }.to raise_error(ArgumentError, "retirement time has not arrived")
    expect(image.reload.retirement_at).to be_within(1.second).of(retirement_at)
    expect(image).to be_deprecated
  end

  it "tracks lifecycle changes with Logidze" do
    image = create(:apple_verification_image, smoke_test: { "passed" => true })

    image.promote!

    expect(image.reload.log_data.versions.size).to be >= 2
  end

  it "records deprecation, retirement, and immediate revocation without making an inactive image schedulable" do
    image = create(:apple_verification_image, :active)

    retirement_at = 2.weeks.from_now
    image.deprecate!(reason: "Xcode successor", retirement_at: retirement_at)
    expect(image).to be_deprecated
    expect(image.retirement_at).to be_present

    travel_to(retirement_at + 1.second) { image.retire!(reason: "migration complete") }
    expect(image).to be_retired
    expect(image).not_to be_schedulable

    revoked = create(:apple_verification_image, :active)
    revoked.revoke!(reason: "security incident")
    expect(revoked).to be_revoked
    expect(revoked).not_to be_schedulable
  end
end
