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

  # @spec EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-008
  it "cancels a confirmed unstarted image request without spending its attempt" do
    record = create(:review_dependency_build, project: project, user: owner, status: "pending_admission",
      receipt: { "limits" => ReviewDependencyBuild::LIMITS, "attempt_consumed" => false })
    reservation = create(:execution_reservation, review_dependency_build: record)

    manager.call(project_id: project.id, action: "cancel", build_id: record.id, confirmed: true)

    expect(reservation.reload.state).to eq("cancelled")
    expect(reservation.cleanup_verified_at).to be_present
    expect(record.reload.status).to eq("deferred")
    expect(record.receipt["attempt_consumed"]).to be(false)
    expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
  end

  # @spec EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-008
  it "does not cancel another project's image request" do
    record = create(:review_dependency_build)
    reservation = create(:execution_reservation, review_dependency_build: record)

    expect do
      manager.call(project_id: project.id, action: "cancel", build_id: record.id, confirmed: true)
    end.to raise_error(ActiveRecord::RecordNotFound)
    expect(reservation.reload.state).to eq("requested")
  end

  # @spec EXECUTION-ADMISSION-008
  it "exposes request resources and expiry without exposing delivery authority" do
    record = create(:review_dependency_build, project: project, user: owner, status: "pending_admission")
    reservation = create(:execution_reservation, review_dependency_build: record)
    inspector = Tools::GetReviewDependencyImages.new(user: owner, session: nil)

    result = inspector.call(project_id: project.id)

    execution = result[:builds].find { |entry| entry[:id] == record.id }.fetch(:execution)
    expect(execution).to include(state: "requested", profile_name: "review_dependency_image",
      memory_bytes: 3.gigabytes, request_expires_at: reservation.reload.request_expires_at)
    expect(execution).not_to have_key(:permit_nonce)
    expect(execution).not_to have_key(:dispatch_job_id)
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
