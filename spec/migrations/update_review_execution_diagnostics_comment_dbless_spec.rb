# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261231221250_update_review_execution_diagnostics_comment")

RSpec.describe UpdateReviewExecutionDiagnosticsComment, :no_db do
  let(:migration) { described_class.new }

  # @spec REVIEW-RESULT-001
  it "enumerates the retained release condition in the column comment" do
    allow(migration).to receive(:change_column_comment)

    migration.up

    expect(migration).to have_received(:change_column_comment)
      .with(:agent_runs, :review_execution_diagnostics, described_class::CURRENT_COMMENT)
  end

  it "restores the previous comment on down so a rolled-back schema dump matches the original migration" do
    allow(migration).to receive(:change_column_comment)

    migration.down

    expect(migration).to have_received(:change_column_comment)
      .with(:agent_runs, :review_execution_diagnostics, described_class::LEGACY_COMMENT)
  end
end
