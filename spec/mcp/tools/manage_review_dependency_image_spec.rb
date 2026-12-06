# frozen_string_literal: true

require "rails_helper"

RSpec.describe Tools::ManageReviewDependencyImage do # @spec CONTAINER-RUNTIME-069
  let(:account) { create(:account) }
  let(:owner) { create(:user, :owner, account: account) }
  let(:project) { create(:project, account: account, created_by: owner) }
  let(:manager) { described_class.new(user: owner, session: nil) }

  it "refuses unconfirmed preparation before any build or IO" do
    expect { manager.call(project_id: project.id, action: "prepare", source_revision: "a" * 40, confirmed: false) }.to raise_error(ArgumentError, /Confirmation/)
    expect(ReviewDependencyBuild.count).to eq(0)
  end

  it "does not let members acquire project image administration" do
    member = create(:user, :member, account: account)
    tool = described_class.new(user: member, session: nil)
    expect { tool.call(project_id: project.id, action: "prepare", confirmed: true) }.to raise_error(Pundit::NotAuthorizedError)
  end

  # @spec CONTAINER-RUNTIME-076
  it "requires confirmation before artifact reconciliation" do
    expect do
      manager.call(project_id: project.id, action: "reconcile", local_image_id: "sha256:#{'a' * 64}", confirmed: false)
    end.to raise_error(ArgumentError, /Confirmation/)
  end

  # @spec CONTAINER-RUNTIME-076
  it "scopes artifact reconciliation to the authorized project" do
    record = create(:review_dependency_build)

    expect do
      manager.call(project_id: project.id, action: "reconcile", build_id: record.id,
        local_image_id: "sha256:#{'a' * 64}", confirmed: true)
    end.to raise_error(ActiveRecord::RecordNotFound)
  end

  it "limits receipts to the authorized project and tenant" do
    record = create(:review_dependency_build, project: project, user: owner)
    create(:review_dependency_build)
    tool = Tools::GetReviewDependencyImages.new(user: owner, session: nil)
    FeatureFlags.enable!(:automatic_prepared_review_dependencies, project: project)
    result = tool.call(project_id: project.id)
    expect(result).to include(automatic_selection_enabled: true, enabled: false, preparation_enabled: false)
    expect(result[:builds].map { |item| item[:id] }).to eq([ record.id ])
    expect { tool.call(project_id: create(:project).id) }.to raise_error(ActiveRecord::RecordNotFound)
  end

  it "queues a confirmed PR review with its registered identity snapshot" do
    FeatureFlags.enable!(:prepared_review_dependencies, project: project)
    record = create(:review_dependency_build, project: project, user: owner, status: "succeeded", receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" })
    image = create(:agent_image, architecture: "arm64", account: account, provenance: { "review_dependencies" => record.manifest })
    record.update!(agent_image: image)
    pr = create(:issue, :pull_request, project: project)
    result = Tools::TriggerAgentRun.new(user: owner, session: nil).call(project_id: project.id, issue_id: pr.id, goal: "review", prepared_review_image_id: image.id, confirmed: true)
    run = AgentRun.find(result[:id])
    expect(run.source_pull_request_number).to eq(pr.github_number)
    expect(run.external_metadata[ReviewDependencyImages::Selection::KEY]["agent_image_id"]).to eq(image.id)
    detail = Tools::GetAgentRun.new(user: owner, session: nil).call(agent_run_id: run.id)
    expect(detail[:prepared_review_image]["agent_image_id"]).to eq(image.id)
  end

  it "rejects prepared images for coding without side effects" do
    tool = Tools::TriggerAgentRun.new(user: owner, session: nil)
    issue = create(:issue, project: project)
    expect { tool.call(project_id: project.id, issue_id: issue.id, goal: "create_pr", prepared_review_image_id: 123, confirmed: true) }.to raise_error(ArgumentError, /PR review/)
    expect(AgentRun.where(project: project)).to be_empty
  end
end
