# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Outcome feedback API" do
  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, account:) }
  let(:project) { create(:project, account:, created_by: user) }
  let(:plaintext) { PersonalAccessToken.generate_plaintext }
  let(:headers) { { "Authorization" => "Bearer #{plaintext}", "Content-Type" => "application/json" } }

  before do
    create(:personal_access_token, user:, account:, scopes: [ "inbox" ], plaintext:)
    FeatureFlags.enable!(:outcome_feedback, project:)
  end

  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-004 OUTCOME-FEEDBACK-009
  it "records and withdraws a general report through the bearer API" do
    post "/api/v1/projects/#{project.id}/outcome_feedback", params: { vote: "negative", target_kind: "project" }.to_json, headers: headers

    expect(response).to have_http_status(:created)
    public_id = response.parsed_body.fetch("public_id")

    post "/api/v1/projects/#{project.id}/outcome_feedback/#{public_id}/withdraw", headers: headers

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("state" => "withdrawn")
  end

  # @spec OUTCOME-FEEDBACK-009
  it "does not reveal another tenant's project" do
    other_project = create(:project)

    post "/api/v1/projects/#{other_project.id}/outcome_feedback", params: { vote: "positive", target_kind: "project" }.to_json, headers: headers

    expect(response).to have_http_status(:not_found)
  end

  # @spec OUTCOME-FEEDBACK-009
  it "does not withdraw feedback through a different project path" do
    other_project = create(:project, account:, created_by: user)
    FeatureFlags.enable!(:outcome_feedback, project: other_project)
    feedback = OutcomeFeedbacks::Record.call(account:, project: other_project, author: user, vote: "negative", target_kind: "project")

    post "/api/v1/projects/#{project.id}/outcome_feedback/#{feedback.public_id}/withdraw", headers: headers

    expect(response).to have_http_status(:not_found)
    expect(feedback.reload).to be_active
  end

  # @spec OUTCOME-FEEDBACK-009
  it "does not let another project owner withdraw the author's feedback" do
    author = create(:user, :owner, account:)
    feedback = OutcomeFeedbacks::Record.call(account:, project:, author:, vote: "negative", target_kind: "project")

    post "/api/v1/projects/#{project.id}/outcome_feedback/#{feedback.public_id}/withdraw", headers: headers

    expect(response).to have_http_status(:forbidden)
    expect(feedback.reload).to be_active
  end
end
