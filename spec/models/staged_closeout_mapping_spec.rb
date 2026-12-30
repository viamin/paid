# frozen_string_literal: true

require "rails_helper"

RSpec.describe StagedCloseoutMapping do
  # @spec STAGED-CLOSEOUT-ADOPTION-005 STAGED-CLOSEOUT-ADOPTION-021
  it "deletes policy amendments before the mapping and project" do
    project = create(:project)
    reviewer = create(:user, :owner, account: project.account)
    issue = create(:issue, project:)
    enrollment = StagedCloseoutEnrollment.create!(account: project.account, project:, reviewed_by: reviewer)
    mapping = described_class.create!(account: project.account, project:, issue:, staged_closeout_enrollment: enrollment,
      reviewed_by: reviewer, criterion_key: "The report renders", criterion_digest: "criterion-digest",
      stage: "pre_merge", phase: "coding", target_shape: "source_pr_head", execution_path: "technical_prerequisite",
      target_key: "recipe-key", target_version: "1", target_digest: "target-digest", freshness_seconds: 3600,
      revision: 1, reviewed_at: Time.current)
    amendment = StagedCloseoutPolicyAmendment.create!(account: project.account, project:, staged_closeout_mapping: mapping,
      reviewed_by: reviewer, retry_policy: { "max_attempts" => 2 }, reviewed_at: Time.current)

    expect { project.destroy! }
      .to change(StagedCloseoutPolicyAmendment, :count).by(-1)
      .and change(described_class, :count).by(-1)
    expect { amendment.reload }.to raise_error(ActiveRecord::RecordNotFound)
  end
end
