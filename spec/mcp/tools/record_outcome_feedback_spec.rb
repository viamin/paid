# frozen_string_literal: true

require "rails_helper"

RSpec.describe Tools::RecordOutcomeFeedback do
  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, account:) }
  let(:session) { create(:chat_session, account:, created_by: user) }
  let(:project) { create(:project, account:, created_by: user) }

  before { FeatureFlags.enable!(:outcome_feedback, project:) }

  # @spec OUTCOME-FEEDBACK-009
  it "uses the same authorized, guarded action as the feedback service" do
    result = described_class.new(user:, session:).call(project_id: project.id, vote: "negative", target_kind: "project")

    expect(result).to include("vote" => "negative", "state" => "active", "generation" => 1)
    expect(project.outcome_feedback.sole.author).to eq(user)
  end

  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-009
  it "withdraws only the author's feedback through the agent action" do
    feedback = OutcomeFeedbacks::Record.call(account:, project:, author: user, vote: "negative", target_kind: "project")

    result = Tools::WithdrawOutcomeFeedback.new(user:, session:).call(public_id: feedback.public_id)

    expect(result).to include("state" => "withdrawn")
  end

  # @spec OUTCOME-FEEDBACK-009
  it "does not resolve a project outside the actor tenant" do
    other_project = create(:project)

    expect {
      described_class.new(user:, session:).call(project_id: other_project.id, vote: "positive", target_kind: "project")
    }.to raise_error(ActiveRecord::RecordNotFound)
  end
end
