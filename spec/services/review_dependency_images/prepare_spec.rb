# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::Prepare do # @spec CONTAINER-RUNTIME-056
  let(:account) { create(:account) }
  let(:owner) { create(:user, :owner, account: account) }
  let(:project) { create(:project, account: account, created_by: owner, owner: "viamin", repo: "paid") }
  let(:backend) { Containers::Backends::LocalDocker.new }
  let(:client) { instance_double(GithubClient) }
  let(:revision) { "a" * 40 }

  before do
    FeatureFlags.enable!(:prepared_review_dependencies, project: project)
    allow(project).to receive(:client).and_return(client)
    allow(client).to receive(:file_content).with("viamin/paid", path: "Gemfile", ref: revision).and_return("source 'https://rubygems.org'")
    allow(client).to receive(:file_content).with("viamin/paid", path: "Gemfile.lock", ref: revision).and_return("locked")
    allow(client).to receive(:file_content).with("viamin/paid", path: "bin/install-temporal-build-tools", ref: revision).and_raise(GithubClient::NotFoundError.new("absent"))
    allow(client).to receive(:contents).with("viamin/paid", path: "vendor", ref: revision).and_return([])
    allow(backend).to receive(:get_image).and_return(instance_double(Docker::Image, id: "sha256:#{'b' * 64}", info: { "Architecture" => "arm64" }))
    allow(backend).to receive_messages(system_info: { "MemTotal" => 32.gigabytes, "NCPU" => 8, "PaidHostMemAvailable" => 16.gigabytes }, list_containers: [])
    allow(backend).to receive(:backing_storage_observation) { { scope: "verified", available_bytes: 20.gigabytes, observed_at: Time.current } }
  end

  it "admits and enqueues just one build for unchanged dependency inputs" do
    first = described_class.call(project: project, user: owner, revision: revision, backend: backend)
    expect(first.status).to eq("queued")
    expect(BuildReviewDependencyImageJob).to have_been_enqueued.with(first.id).once
    first.update!(status: "failed")
    expect(described_class.call(project: project, user: owner, revision: revision, backend: backend)).to eq(first)
    expect(BuildReviewDependencyImageJob).to have_been_enqueued.with(first.id).once
  end

  it "defers unverified storage without consuming a build or queuing work" do
    allow(backend).to receive(:backing_storage_observation).and_return({ reason: "unverified" })
    expect { described_class.call(project: project, user: owner, revision: revision, backend: backend) }.to raise_error(ArgumentError, /storage/)
    expect(ReviewDependencyBuild.count).to eq(0)
    expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
  end

  it "refuses a disabled pilot before fetching source" do
    FeatureFlags.disable!(:prepared_review_dependencies, project: project)
    expect { described_class.call(project: project, user: owner, revision: revision, backend: backend) }.to raise_error(ArgumentError, /disabled/)
    expect(backend).not_to have_received(:get_image)
  end

  it "honors project execution controls before source or image IO" do
    create(:execution_control, scope: "project", project: project, enabled: true)
    expect { described_class.call(project: project, user: owner, revision: revision, backend: backend) }.to raise_error(described_class::DeferredError, /execution control/)
    expect(backend).not_to have_received(:get_image)
  end

  it "allows only an explicitly confirmed request to requeue an unspent deferral" do
    record = described_class.call(project: project, user: owner, revision: revision, backend: backend)
    record.update!(status: "deferred", receipt: record.receipt.merge("attempt_consumed" => false))
    resumed = described_class.call(project: project, user: owner, revision: revision, backend: backend)
    expect(resumed.id).to eq(record.id)
    expect(resumed.status).to eq("queued")
  end
end
