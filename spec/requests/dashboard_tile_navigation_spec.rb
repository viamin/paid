# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Dashboard tile navigation" do
  include_context "with stable dashboard project"

  let(:user) { create(:user, account: account) }

  before { sign_in user }

  %w[
    metrics performance decision_metrics eligibility_breakdown queue_preview
    recent_activity runner_health queue_health github_health auth_health
    knowledge_stats pr_cycle_time
  ].each do |tile|
    # @spec DASHBOARD-FRAME-CACHE-009
    it "redirects a direct #{tile} visit to the full dashboard" do
      get public_send("dashboard_#{tile}_path")

      expect(response).to redirect_to(dashboard_path)
    end
  end

  # @spec DASHBOARD-FRAME-CACHE-009
  it "redirects without calculating tile statistics" do
    expect(Dashboard::Stats).not_to receive(:call)

    get dashboard_metrics_path

    expect(response).to redirect_to(dashboard_path)
  end

  # @spec DASHBOARD-FRAME-CACHE-009
  it "preserves dashboard filters and ignores unrelated redirect parameters" do
    get dashboard_performance_path,
      params: { time_range: "7d", status: "failed", goal: "create_pr", return_to: "https://example.com", project_id: 99 }

    expect(response).to redirect_to(dashboard_path(time_range: "7d", status: "failed", goal: "create_pr"))
  end

  # @spec DASHBOARD-FRAME-CACHE-009
  it "keeps authentication ahead of the tile redirect" do
    sign_out user

    get dashboard_metrics_path

    expect(response).to redirect_to(new_user_session_path)
  end
end
