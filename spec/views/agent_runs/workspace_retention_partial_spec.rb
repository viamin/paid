# frozen_string_literal: true

require "rails_helper"

RSpec.describe "agent_runs/_workspace_retention", type: :view do # @spec CONTAINER-RUNTIME-092
  let(:retention) do
    { "active" => true, "retained_until" => "2026-12-17T12:00:00Z",
      "host" => "remote", "workspace_volume" => "paid-workspace-123" }
  end

  it "distinguishes a reservation from verified recovered contents" do
    render partial: "agent_runs/workspace_retention", locals: { retention: }
    expect(rendered).to include("Workspace recovery", "2026-12-17T12:00:00Z", "paid-workspace-123",
      "contents have not been verified", "Retention does not change the run")
  end

  it "does not claim expired work is still available" do
    render partial: "agent_runs/workspace_retention", locals: { retention: retention.merge("active" => false) }
    expect(rendered).to include("reservation is no longer active", "Availability and contents must be checked")
    expect(rendered).not_to include("Workspace reserved until")
  end
end
