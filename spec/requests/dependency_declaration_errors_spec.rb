# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Dependency declaration errors" do
  let(:user) { create(:user) }
  let(:project) { create(:project, account: user.account) }

  before { sign_in user }

  # @spec DEPENDENCY-DECLARATIONS-014
  it "explains the technical block and safely renders its diagnostic" do
    diagnostic = 'Invalid marker <script>alert("unexpected")</script>'
    create(:issue, project:, dependency_declaration_error: diagnostic)

    get project_path(project)

    expect(response).to have_http_status(:ok)
    badge = Nokogiri::HTML(response.body).at_css('[data-testid="dependency-declaration-error"]')
    expect(badge.text).to include("Fix dependency declaration")
    expect(badge["title"]).to eq(diagnostic)
    expect(response.body).not_to include('<script>alert("unexpected")</script>')
  end

  # @spec DEPENDENCY-DECLARATIONS-017
  it "shows a sync wait for a valid declaration awaiting a target" do
    create(:issue, project:, dependency_declaration_error: "Waiting for local prerequisite sync: #6633")
    get project_path(project)
    badge = Nokogiri::HTML(response.body).at_css('[data-testid="dependency-declaration-error"]')
    expect(badge.text).to include("Waiting for dependency sync")
    expect(badge["title"]).to include("#6633")
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "does not show the error badge for a valid issue" do
    create(:issue, project:)

    get project_path(project)

    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include('data-testid="dependency-declaration-error"')
  end
end
