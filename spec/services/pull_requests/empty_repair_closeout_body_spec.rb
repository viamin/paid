# frozen_string_literal: true

require "rails_helper"

RSpec.describe PullRequests::EmptyRepairCloseoutBody do
  let(:project) { create(:project) }
  let(:issue) { create(:issue, project:, github_number: 42) }

  it "publishes a withdrawn repair as actionable source tracking" do # @spec FOCUSED-RUN-008
    body = described_class.call(body: "## Summary\n\nFixes #42", issue:, project:, outcome: :withdrawn)

    expect(body).to include("Tracks #42", "Repair withdrawn", "Continue repair on this pull request.")
    expect(body).not_to match(/(?:Closes|Fixes|Resolves)\s+#42/i)
  end

  it "replaces an earlier closeout section when source acceptance is represented" do # @spec FOCUSED-RUN-008
    original = "## Summary\n\nTracks #42\n\n## Delivery closeout\n\n- Delivery: Old result"

    body = described_class.call(body: original, issue:, project:, outcome: :already_represented)

    expect(body.scan("## Delivery closeout")).to eq([ "## Delivery closeout" ])
    expect(body).to include("Closes #42", "Source acceptance is already represented")
    expect(body).not_to include("Old result")
  end

  it "preserves the separator before the following section" do # @spec FOCUSED-RUN-008
    original = "## Delivery closeout\n\n- Delivery: Old result\n\n## Other\n\nStill current"

    body = described_class.call(body: original, issue:, project:, outcome: :withdrawn)

    expect(body).to include("Continue repair on this pull request.\n\n## Other")
  end
end
