# frozen_string_literal: true

require "rails_helper"

RSpec.describe ExecutionAdmission::ProducerInventory do
  # @spec EXECUTION-ADMISSION-010
  it "keeps strict activation unavailable until every producer family has operating evidence" do
    inventory = described_class.current

    expect(inventory.strict_activation_available?).to be(false)
    expect(inventory.unresolved.map(&:key)).to contain_exactly(
      :agent_run_and_native_execution,
      :chat_workspace_and_text,
      :knowledge_and_embedding,
      :preview_browser_and_mcp,
      :shared_services,
      :warm_pools,
      :credential_and_login_helpers,
      :host_and_sdk_probes,
      :paid_cli_build_publication_and_daemon,
      :backend_create_and_start,
      :bootstrap_control_and_external_providers
    )
  end

  # @spec EXECUTION-ADMISSION-010
  it "records the delivered image adapter separately from unverified families" do
    image = described_class.current.fetch(:review_dependency_images)

    expect(image).to have_attributes(
      implementation: :implemented,
      source_verification: :source_tested,
      operating_verification: :not_run,
      availability: :registered
    )
    expect(image.owner).to eq("#6152")
  end

  # @spec EXECUTION-ADMISSION-010
  it "registers a source path that still exists for every producer family" do
    expect(described_class.current.source_drift).to be_empty
  end

  # @spec EXECUTION-ADMISSION-010
  it "fails conformance when a registered source path disappears" do
    inventory = described_class.new(entries: [
      described_class::Entry.new(key: :image, owner: "#6152", paths: [ "missing/source.rb" ],
        implementation: :implemented, source_verification: :source_tested,
        operating_verification: :not_run, availability: :registered)
    ])

    expect(inventory.source_drift).to eq([ "missing/source.rb" ])
    expect(inventory.strict_activation_available?).to be(false)
  end
end
