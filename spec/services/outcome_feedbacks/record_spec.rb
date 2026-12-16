# frozen_string_literal: true

require "rails_helper"

RSpec.describe OutcomeFeedbacks::Record do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:project) { create(:project, account:, created_by: author) }
  let(:feature_intent) { create(:feature_intent, project:) }

  before { FeatureFlags.enable!(:outcome_feedback, project:) }

  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-002
  it "persists a revision-bound vote without explanatory text" do
    feedback = record(vote: "positive", feature_intent:, implementation_revision: "head-a", acceptance_revision: "design-a")

    expect(feedback).to have_attributes(
      account:, project:, author:, feature_intent:, vote: "positive", state: "active",
      implementation_revision: "head-a", acceptance_revision: "design-a"
    )
    expect(feedback.histories).to contain_exactly(have_attributes(event: "submitted", actor: author, vote: "positive"))
  end

  # @spec OUTCOME-FEEDBACK-004
  it "retains a general negative report with unknown feature and revisions" do
    feedback = record(vote: "negative", target_kind: "project")

    expect(feedback).to have_attributes(feature_intent: nil, implementation_revision: nil, acceptance_revision: nil)
    expect(feedback.expected_behavior).to be_nil
    expect(feedback.observed_behavior).to be_nil
  end

  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-002
  it "withdraws the original vote and creates a later feedback generation when changed" do
    original = record(vote: "negative", feature_intent:, observed_behavior: "Broken", implementation_revision: "head-a")
    replacement = record(vote: "positive", feature_intent:, implementation_revision: "head-b")

    expect(original.reload).to have_attributes(state: "withdrawn", withdrawn_at: be_present)
    expect(original.histories.pluck(:event)).to contain_exactly("submitted", "withdrawn")
    expect(original.histories.find_by!(event: "withdrawn")).to have_attributes(
      vote: "negative", observed_behavior: "Broken", implementation_revision: "head-a"
    )
    expect(replacement).to have_attributes(state: "active", generation: 2, implementation_revision: "head-b")
  end

  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-002
  it "continues the retained generation after explicit withdrawal and deduplicates its retry" do
    original = record(vote: "negative", feature_intent:, implementation_revision: "head-a")
    OutcomeFeedbacks::Withdraw.call(feedback: original, actor: author)

    replacement = record(vote: "negative", feature_intent:, implementation_revision: "head-a")

    expect(replacement).to have_attributes(generation: 2, state: "active")
    expect(record(vote: "negative", feature_intent:, implementation_revision: "head-a")).to eq(replacement)
    expect(original.reload).to have_attributes(generation: 1, state: "withdrawn")
    expect(replacement.histories.pluck(:event)).to eq([ "submitted" ])
  end

  # @spec OUTCOME-FEEDBACK-002
  it "protects retained history from direct database mutation" do
    feedback = record(vote: "positive", target_kind: "project")
    history = feedback.histories.sole

    expect {
      OutcomeFeedbackHistory.transaction(requires_new: true) do
        OutcomeFeedbackHistory.where(id: history.id).update_all(vote: "negative")
      end
    }.to raise_error(ActiveRecord::StatementInvalid, /outcome feedback history is append-only/)

    expect(history.reload.vote).to eq("positive")
  end

  # @spec OUTCOME-FEEDBACK-002 OUTCOME-FEEDBACK-009
  it "keeps distinct criterion identities separate when their fields contain delimiters" do
    first = record(vote: "negative", target_kind: "criterion", feature_intent:,
      criterion_key: "ready:review", criterion_revision: "revision")
    second = record(vote: "negative", target_kind: "criterion", feature_intent:,
      criterion_key: "ready", criterion_revision: "review:revision")

    expect(second).not_to eq(first)
    expect(first.reload).to have_attributes(state: "active", criterion_key: "ready:review", criterion_revision: "revision")
    expect(second.reload).to have_attributes(state: "active", criterion_key: "ready", criterion_revision: "review:revision")
  end

  # @spec OUTCOME-FEEDBACK-002 OUTCOME-FEEDBACK-009
  it "rejects criterion identities that cannot fit their persisted lookup key" do
    expect {
      record(vote: "negative", target_kind: "criterion", feature_intent:,
        criterion_key: "k" * 130, criterion_revision: "r" * 130)
    }.to raise_error(ActiveRecord::RecordInvalid, /Target key is too long/)
  end

  %i[criterion_key criterion_revision implementation_revision acceptance_revision expected_behavior observed_behavior].each do |field|
    # @spec OUTCOME-FEEDBACK-002 OUTCOME-FEEDBACK-004
    it "rejects non-string #{field} before recording or comparing a submission" do
      attributes = { criterion_key: "criterion", criterion_revision: "revision", field => 123 }

      expect {
        record(vote: "negative", target_kind: "criterion", feature_intent:, **attributes)
      }.to raise_error(described_class::InvalidScopeError, /#{field} must be a string/)
      expect(OutcomeFeedback.count).to eq(0)
      expect(OutcomeFeedbackHistory.count).to eq(0)
    end
  end

  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-005
  it "treats a retry as the original submission and does not create a quality metric" do
    quality_metric_count = QualityMetric.count

    expect {
      first = record(vote: "negative", feature_intent:, implementation_revision: "head-a")
      expect(record(vote: "negative", feature_intent:, implementation_revision: "head-a")).to eq(first)
    }.to change(OutcomeFeedback, :count).by(1)
    expect(QualityMetric.count).to eq(quality_metric_count)
  end

  # @spec OUTCOME-FEEDBACK-011
  it "rejects collection while the project flag is disabled without deleting prior feedback" do
    existing = record(vote: "positive", feature_intent:)
    FeatureFlags.disable!(:outcome_feedback, project:)

    expect { record(vote: "negative", feature_intent:) }
      .to raise_error(described_class::FeatureDisabledError)
    expect(OutcomeFeedback.find(existing.id)).to be_present
  end

  # @spec OUTCOME-FEEDBACK-009
  it "rejects an actor or target from another tenant" do
    other_account = create(:account)
    other_author = create(:user, account: other_account)
    other_project = create(:project, account: other_account, created_by: other_author)
    other_feature = create(:feature_intent, project: other_project)

    expect { record(vote: "positive", feature_intent: other_feature) }
      .to raise_error(described_class::InvalidScopeError, "Feature must belong to the feedback project")
    expect { described_class.call(account:, project:, author: other_author, vote: "positive", target_kind: "project") }
      .to raise_error(described_class::InvalidScopeError, "Author must belong to the feedback account")
  end

  private

  def record(vote:, target_kind: "feature", **attributes)
    described_class.call(account:, project:, author:, vote:, target_kind:, **attributes)
  end
end
