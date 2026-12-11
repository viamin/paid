# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::PrewarmJob do
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-022 TENANT-ACCESS-001
  it "resolves the target tenant before prewarming and restores the caller's context" do
    project = create(:project, owner: "viamin", repo: "paid")
    other_account = create(:account)
    client = instance_double(GithubClient)
    create(:review_dependency_build, project: project)
    FeatureFlags.enable!(:automatic_prepared_review_dependencies, project: project)
    allow(GithubClient).to receive(:new).and_return(client)
    expect(client).to receive(:default_branch_head).with(project.full_name).and_return(sha: "unknown")
    expect(Rails.logger).to receive(:warn).with(hash_including(
      message: "review_dependencies.prewarm_failed", project_id: project.id, error_class: "ArgumentError"))

    TenantContext.with(other_account) do
      described_class.new.perform(project.id)
      expect(Current.account).to eq(other_account)
    end
  end
end
