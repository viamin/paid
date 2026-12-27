# frozen_string_literal: true

require "rails_helper"

# @spec DESIGN-RECONCILIATION-001 OPERATOR-INBOX-020
RSpec.describe "dashboard/_inbox_detail_traceability_gap", type: :view do
  let(:project) { build_stubbed(:project) }

  def render_finding(evidence)
    finding = build_stubbed(:design_artifact_finding, project:, state: "unverifiable", evidence:)
    entry = Inbox::Queue::Entry.new(
      id: "traceability_gap:#{finding.id}", kind: Inbox::Queue::TRACEABILITY_GAP_KIND,
      project:, record: finding, tasks: evidence
    )
    render partial: "dashboard/inbox_detail_traceability_gap", locals: { entry: }
    Nokogiri::HTML.fragment(rendered)
  end

  it "shows the semantic recovery reason and existing-work action without offering a new issue" do
    document = render_finding([ "No explicit qualified issue links were found", "Semantic assessment was unavailable" ])

    expect(document.text).to include("Semantic coverage could not be assessed", "Semantic assessment was unavailable")
    expect(document.text).not_to include("Restore access", "File a new issue")
    expect(document.at_css('input[name="resolution[issue_id]"]')).to be_present
    expect(document.at_css('input[name="resolution[revision]"]')).to be_present
    expect(document.text).to include("Recheck")
    expect(document.at_css('form[action*="file_issue"]')).to be_nil
  end

  it "keeps incomplete GitHub coverage on the existing access and recheck path" do
    document = render_finding([ "GitHub coverage was incomplete" ])

    expect(document.text).to include("Coverage could not be read", "Restore access", "Recheck")
    expect(document.at_css('input[name="resolution[issue_id]"]')).to be_nil
    expect(document.at_css('form[action*="file_issue"]')).to be_nil
  end
end
