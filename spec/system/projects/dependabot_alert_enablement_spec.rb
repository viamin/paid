# frozen_string_literal: true

require "rails_helper"
require "warden/test/helpers"

RSpec.describe "Dependabot alert enablement", system_driver: :rack_test, type: :system do
  include Warden::Test::Helpers

  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, account: account) }
  let(:project) { create(:project, account: account, owner: "owner", repo: "repo") }

  before do
    allow(ProjectWorkflowManager).to receive(:start_polling)
    allow(Projects::ForkParentPrefill).to receive(:call)
      .and_return(Projects::ForkParentPrefill::Prefill.unavailable("github_request_failed"))
    allow(Projects::Screenshots::RepoConfig).to receive(:call)
      .and_return(Projects::Screenshots::RepoConfig::Result.new(config: {}, content: nil, error: nil))
    Warden.test_mode!
    login_as(user, scope: :user)
    publish_ingestion_notification(metadata: { project_id: project.id, reason: "disabled_repository_configuration" })
  end

  after { Warden.test_reset! }

  # @spec DEPENDABOT-COVERAGE-002
  it "offers an explicit setting action without implying automatic security update PRs" do
    visit edit_project_path(project)

    expect(page).to have_content("Dependabot alerts are disabled for owner/repo")
    expect(page).to have_button("Enable Dependabot alerts")
    expect(page).to have_content("dependency graph")
    expect(page).to have_content("Automatic security update pull requests are a separate GitHub setting")
  end

  # @spec DEPENDABOT-COVERAGE-002
  it "derives the settings link from the repository, never from notification metadata" do
    publish_ingestion_notification(metadata: {
      project_id: project.id, reason: "permission_denied", github_settings_url: "javascript:alert(document.domain)"
    })

    visit edit_project_path(project)

    expect(page).to have_content("Paid cannot read Dependabot alerts")
    expect(page).to have_link(
      "Open GitHub security settings",
      href: "https://github.com/#{project.full_name}/settings/security_analysis"
    )
  end

  private

  def publish_ingestion_notification(metadata:)
    Notifications::Publish.call(
      account:, source: "dependabot_alert_coverage_ingestion", subject: project,
      severity: :error, blocking: true, nav_section: "projects",
      title: "Dependabot alerts are disabled for this repository", description: "Disabled",
      metadata: metadata
    )
  end
end
