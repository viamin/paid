# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::Prewarm do
  let(:project) { create(:project, owner: "viamin", repo: "paid") }
  let(:client) { instance_double(GithubClient) }
  let(:backend) { Containers::Backends::LocalDocker.new }

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-022
  it "does not substitute a stale build revision when current-head lookup fails" do
    create(:review_dependency_build, project: project, source_revision: "a" * 40)
    allow(client).to receive(:default_branch_head).with(project.full_name).and_raise(GithubClient::Error.new("unavailable"))
    expect(backend).not_to receive(:get_image)

    expect { described_class.call(project: project, client: client, backend: backend) }.to raise_error(GithubClient::Error)
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-022
  it "rejects malformed current-head identity without using an earlier build" do
    create(:review_dependency_build, project: project, source_revision: "a" * 40)
    allow(client).to receive(:default_branch_head).with(project.full_name).and_return(sha: "unknown")
    expect(backend).not_to receive(:get_image)

    expect { described_class.call(project: project, client: client, backend: backend) }.to raise_error(ArgumentError, /current default-branch/)
  end
end
