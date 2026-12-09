# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe ExceptionHandler::RepairTarget do
  # @spec EXCEPTION-NOTIFY-005
  include_context "with stable project"

  let(:issue) { create(:issue, project:, github_number: 6143, body: "Incident report") }

  it "does not treat another tenant's incident as this issue's pending target" do
    other_account = create(:account)
    other_project = create(:project, account: other_account)
    create(:exception_incident, account: other_account, project: other_project,
      github_issue_number: issue.github_number)

    expect(described_class.pending?(issue)).to be(false)
  end

  it "does not treat a legacy incident without the pending marker as pending" do
    create(:exception_incident, account: project.account, project:, github_issue_number: issue.github_number)

    expect(described_class.pending?(issue)).to be(false)
  end

  it "replaces only the pending target while retaining the incident report" do
    create(:exception_incident, account: project.account, project:, github_issue_number: issue.github_number)
    issue.update!(body: "Incident report\n\n#{described_class::HEADING}\n#{described_class::PENDING}")
    client = instance_double(GithubClient)
    allow(client).to receive(:issue).and_return(OpenStruct.new(body: issue.body))
    allow(client).to receive(:update_issue)

    described_class.call(issue:, client:, target: "The failing collector path has an assessable timeout repair.")

    expect(issue.reload.body).to include("Incident report", "assessable timeout repair")
    expect(issue.body).not_to include(described_class::PENDING)
  end

  # @spec EXCEPTION-NOTIFY-005
  it "preserves the local pending target when the provider marker is missing" do
    create(:exception_incident, account: project.account, project:, github_issue_number: issue.github_number)
    pending_body = "Incident report\n\n#{described_class::HEADING}\n#{described_class::PENDING}"
    issue.update!(body: pending_body)
    client = instance_double(GithubClient)
    allow(client).to receive(:issue).and_return(OpenStruct.new(body: "Edited incident report"))
    allow(client).to receive(:update_issue)

    result = described_class.call(issue:, client:, target: "Repair the failing collector timeout.")

    expect(result).to be_nil
    expect(client).not_to have_received(:update_issue)
    expect(issue.reload.body).to eq(pending_body)
    expect(described_class.pending?(issue)).to be(true)
  end
end
