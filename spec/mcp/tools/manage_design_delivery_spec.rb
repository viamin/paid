# frozen_string_literal: true

require "rails_helper"

RSpec.describe Tools::ManageDesignDelivery do
  let(:owner) { create(:user, :owner) }
  let(:project) { create(:project, account: owner.account, created_by: owner) }
  let(:session) { create(:chat_session, account: owner.account, created_by: owner, project:) }
  let(:issue) { create(:issue, project:) }
  let(:tool) { described_class.new(user: owner, session:) }

  # @spec AUTO-MERGE-022
  it "requires an explicit confirmed design delegation" do
    expect { tool.call(project_id: project.id, issue_id: issue.id, action: "approve", confirmed: false) }
      .to raise_error(ArgumentError, /Confirmation/)
    expect(DesignDeliveryAuthorization.count).to eq(0)
  end

  # @spec AUTO-MERGE-022
  it "does not let an ordinary member delegate merge" do
    member = create(:user, :member, account: owner.account)
    member_session = create(:chat_session, account: owner.account, created_by: member, project:)
    expect {
      described_class.new(user: member, session: member_session)
        .call(project_id: project.id, issue_id: issue.id, action: "approve", confirmed: true)
    }.to raise_error(Pundit::NotAuthorizedError)
  end
end
