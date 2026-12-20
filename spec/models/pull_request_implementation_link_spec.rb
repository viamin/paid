# frozen_string_literal: true

require "rails_helper"

RSpec.describe PullRequestImplementationLink, type: :model do
  it "requires a PR and a source issue from the same project" do # @spec PRIORITY-LABEL-SYNC-006
    link = build(:pull_request_implementation_link,
      pull_request: create(:issue, :pull_request), issue: create(:issue))

    expect(link).not_to be_valid
    expect(link.errors[:issue]).to include("must belong to the pull request project")
  end
end
