# frozen_string_literal: true

require "rails_helper"

RSpec.describe OutcomeFeedback do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:project) { create(:project, account:, created_by: author) }

  def record(project:, author:)
    FeatureFlags.enable!(:outcome_feedback, project:)
    OutcomeFeedbacks::Record.call(account: project.account, project:, author:, vote: "positive", target_kind: "project")
  end

  # @spec OUTCOME-FEEDBACK-002
  it "deletes only the destroyed project's feedback and history" do
    feedback = record(project:, author:)
    history_id = feedback.histories.sole.id
    other_project = create(:project, account:, created_by: author)
    retained = record(project: other_project, author:)

    expect { project.destroy! }.not_to raise_error
    expect(described_class.exists?(feedback.id)).to be(false)
    expect(OutcomeFeedbackHistory.exists?(history_id)).to be(false)
    expect(retained.reload.histories.count).to eq(1)
  end

  # @spec OUTCOME-FEEDBACK-002
  it "allows account teardown before deleting its feedback authors" do
    feedback = record(project:, author:)
    history_id = feedback.histories.sole.id

    expect { account.destroy! }.not_to raise_error
    expect(described_class.exists?(feedback.id)).to be(false)
    expect(OutcomeFeedbackHistory.exists?(history_id)).to be(false)
    expect(User.exists?(author.id)).to be(false)
  end

  # @spec OUTCOME-FEEDBACK-002
  it "retains feedback when its author alone is deleted" do
    feedback = record(project:, author:)

    expect { author.destroy! }.to raise_error(ActiveRecord::DeleteRestrictionError)
    expect(feedback.reload.histories.count).to eq(1)
  end

  # @spec OUTCOME-FEEDBACK-002
  it "rejects direct history deletion and individual feedback deletion" do
    feedback = record(project:, author:)
    history = feedback.histories.sole

    expect { history.destroy! }.to raise_error(ActiveRecord::ReadOnlyRecord)
    expect { feedback.destroy! }.to raise_error(ActiveRecord::DeleteRestrictionError)
    expect {
      OutcomeFeedbackHistory.transaction(requires_new: true) do
        OutcomeFeedbackHistory.where(id: history.id).delete_all
      end
    }.to raise_error(ActiveRecord::StatementInvalid, /outcome feedback history is append-only/)
    expect(history.reload.vote).to eq("positive")
  end
end
