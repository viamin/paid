# frozen_string_literal: true

require "rails_helper"

RSpec.describe DesignDeliveries::Authorize do
  let(:owner) { create(:user, :owner) }
  let(:project) { create(:project, account: owner.account, created_by: owner, auto_merge_mode: "off") }
  let(:issue) { create(:issue, project:, body: "Specify the design and its boundaries.") }
  let(:pull_request) { create(:issue, :pull_request, project:) }
  let(:head) { "a" * 40 }
  let(:client) { instance_double(GithubClient) }
  let(:input) do
    { issue:, pull_request:, actor: owner, head_sha: head,
      intent_revision: PartialCloseouts::Assessment.intent_revision_for(issue),
      criteria: [ "Specify the design and its boundaries." ], client: }
  end

  before do
    allow(client).to receive(:pull_request).with(project.full_name, pull_request.github_number)
      .and_return(Struct.new(:head, :state, :merged).new(Struct.new(:sha).new(head), "open", false))
  end

  # @spec AUTO-MERGE-024
  it "persists only the confirmed revision without changing project defaults" do
    authorization = described_class.call(**input)
    expect(authorization).to have_attributes(issue_id: issue.id, pull_request_id: pull_request.id,
      head_sha: head, repository: project.full_name, criteria: input[:criteria], authorized_by_id: owner.id)
    expect(project.reload.auto_merge_mode).to eq("off")
    expect(authorization).to be_current
  end

  # @spec AUTO-MERGE-024
  it "refuses a stale reviewed head" do
    expect { described_class.call(**input.merge(head_sha: "b" * 40)) }.to raise_error(ArgumentError, /head/)
  end

  # @spec AUTO-MERGE-024
  it "refuses a stale issue revision" do
    expect { described_class.call(**input.merge(intent_revision: "old")) }.to raise_error(ArgumentError, /intent/)
  end

  # @spec AUTO-MERGE-024
  it "refuses a non-owner" do
    member = create(:user, :member, account: owner.account)
    expect { described_class.call(**input.merge(actor: member)) }.to raise_error(Pundit::NotAuthorizedError)
  end

  # @spec AUTO-MERGE-024
  it "refuses a target in another repository" do
    expect { described_class.call(**input.merge(issue: create(:issue, project: create(:project, account: owner.account)))) }.to raise_error(ArgumentError)
  end

  # @spec AUTO-MERGE-024
  it "invalidates authorization when intent changes" do
    authorization = described_class.call(**input)
    issue.update!(body: "Implement the design too")
    expect(authorization.reload).not_to be_current
  end

  # @spec PARTIAL-CLOSEOUT-077
  it "retains reviewed scope in the acceptance audit inventory after merge" do
    authorization = described_class.call(**input)
    authorization.update!(merged_sha: "c" * 40)
    expect(PartialCloseouts::Assessment.recorded_scope_for(issue)).to include(*authorization.reviewed_scope)
  end

  # @spec AUTO-MERGE-024
  it "reuses a duplicate decision and preserves revocation" do
    first = described_class.call(**input)
    expect(described_class.call(**input).id).to eq(first.id)
    first.update!(revoked_at: Time.current)
    expect(first).not_to be_current
  end

  # @spec AUTO-MERGE-024
  it "withdraws authority after the actor loses the delegation role" do
    authorization = described_class.call(**input)
    owner.account_membership_for(owner.account).update!(role: :member)
    expect(authorization).not_to be_current
  end
end
