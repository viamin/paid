# frozen_string_literal: true

require "rails_helper"

# @spec TIME-LIMIT-RECOVERY-005
RSpec.describe TimeLimitRecoveryGrant do
  it "is valid when granted with a successor" do
    grant = create(:time_limit_recovery_grant)

    expect(grant).to be_valid
  end

  it "requires a successor when granted" do
    grant = build(:time_limit_recovery_grant, successor_agent_run: nil)

    expect(grant).not_to be_valid
    expect(grant.errors[:successor_agent_run]).to be_present
  end

  it "requires a reason when refused" do
    grant = build(:time_limit_recovery_grant, :refused, reason: nil)

    expect(grant).not_to be_valid
    expect(grant.errors[:reason]).to be_present
  end

  it "is valid when refused with a reason and no successor" do
    grant = build(:time_limit_recovery_grant, :refused)

    expect(grant).to be_valid
    expect(grant).to be_refused
    expect(grant).not_to be_granted
  end

  it "enforces at most one granted row per issue at the database level" do
    issue = create(:issue)
    create(:time_limit_recovery_grant, project: issue.project, issue:)

    duplicate = build(:time_limit_recovery_grant, project: issue.project, issue:)

    expect { duplicate.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
  end
end
