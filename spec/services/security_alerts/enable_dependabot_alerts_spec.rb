# frozen_string_literal: true

require "rails_helper"

RSpec.describe SecurityAlerts::EnableDependabotAlerts do
  let(:project) { create(:project, security_alert_types: [ "dependabot" ]) }
  let(:client) { instance_double(GithubClient) }

  before do
    allow(ProjectWorkflowManager).to receive(:start_polling)
    allow(project).to receive(:client).and_return(client)
    Notifications::Publish.call(
      account: project.account, source: "dependabot_alert_coverage_ingestion", subject: project,
      severity: :error, blocking: true, nav_section: "projects",
      title: "Dependabot alerts are disabled for this repository", description: "Disabled",
      metadata: { project_id: project.id, reason: "disabled_repository_configuration" }
    )
  end

  # @spec DEPENDABOT-COVERAGE-002
  it "enables a disabled repository, verifies discovery, and resolves the stale warning" do
    allow(client).to receive(:dependabot_alerts_enabled?).with(project.full_name).and_return(false, true)
    allow(client).to receive(:enable_dependabot_alerts).with(project.full_name).and_return(true)
    allow(client).to receive(:dependabot_alerts).with(project.full_name).and_return([])

    result = described_class.call(project: project)

    expect(result.status).to eq(:enabled)
    expect(client).to have_received(:enable_dependabot_alerts).with(project.full_name).once
    expect(client).to have_received(:dependabot_alerts).with(project.full_name).once
    expect(project.reload.last_dependabot_scan_at).to be_present
    expect(Notification.active.find_by(source: "dependabot_alert_coverage_ingestion", subject: project)).to be_nil
  end

  # @spec DEPENDABOT-COVERAGE-002
  # @spec GITHUB-SYNC-017
  it "treats a 404 that survives the PAT fallback as disabled and enables the repository" do
    reads = 0
    allow(client).to receive(:dependabot_alerts_enabled?).with(project.full_name) do
      reads += 1
      raise GithubClient::NotFoundError, "Not Found" if reads == 1

      true
    end
    allow(client).to receive(:enable_dependabot_alerts).with(project.full_name).and_return(true)
    allow(client).to receive(:dependabot_alerts).with(project.full_name).and_return([])

    result = described_class.call(project: project)

    expect(result.status).to eq(:enabled)
    expect(client).to have_received(:enable_dependabot_alerts).with(project.full_name).once
    expect(Notification.active.find_by(source: "dependabot_alert_coverage_ingestion", subject: project)).to be_nil
  end

  # @spec DEPENDABOT-COVERAGE-002
  it "does not write when GitHub already has alerts enabled, but still verifies discovery" do
    allow(client).to receive(:dependabot_alerts_enabled?).with(project.full_name).and_return(true)
    allow(client).to receive(:enable_dependabot_alerts)
    allow(client).to receive(:dependabot_alerts).with(project.full_name).and_return([])

    result = described_class.call(project: project)

    expect(result.status).to eq(:already_enabled)
    expect(client).not_to have_received(:enable_dependabot_alerts)
    expect(Notification.active.find_by(source: "dependabot_alert_coverage_ingestion", subject: project)).to be_nil
  end

  # @spec DEPENDABOT-COVERAGE-002
  it "retains the warning when GitHub denies Administration: write" do
    allow(client).to receive(:dependabot_alerts_enabled?).with(project.full_name).and_return(false)
    allow(client).to receive(:enable_dependabot_alerts).with(project.full_name)
      .and_raise(GithubClient::ApiError.new("Resource not accessible by integration", status: 403))

    expect { described_class.call(project: project) }.to raise_error(GithubClient::ApiError)
    expect(Notification.active.find_by(source: "dependabot_alert_coverage_ingestion", subject: project)).to be_present
  end

  # @spec DEPENDABOT-COVERAGE-002
  it "retains the warning when the post-enable read-back still reports 404" do
    allow(client).to receive(:dependabot_alerts_enabled?).with(project.full_name)
      .and_raise(GithubClient::NotFoundError.new("Not Found"))
    allow(client).to receive(:enable_dependabot_alerts).with(project.full_name).and_return(true)
    allow(client).to receive(:dependabot_alerts)

    expect { described_class.call(project: project) }.to raise_error(GithubClient::ApiError)
    expect(client).not_to have_received(:dependabot_alerts)
    expect(Notification.active.find_by(source: "dependabot_alert_coverage_ingestion", subject: project)).to be_present
  end

  # @spec DEPENDABOT-COVERAGE-002
  it "retains the warning when enabling succeeds but alert discovery is denied" do
    allow(client).to receive(:dependabot_alerts_enabled?).with(project.full_name).and_return(false, true)
    allow(client).to receive(:enable_dependabot_alerts).with(project.full_name).and_return(true)
    allow(client).to receive(:dependabot_alerts).with(project.full_name)
      .and_raise(GithubClient::ApiError.new("Resource not accessible by personal access token", status: 403))

    expect { described_class.call(project: project) }.to raise_error(GithubClient::ApiError)
    expect(project.reload.last_dependabot_scan_at).to be_nil
    expect(Notification.active.find_by(source: "dependabot_alert_coverage_ingestion", subject: project)).to be_present
  end
end
