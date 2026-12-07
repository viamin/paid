# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::Prepare do # @spec CONTAINER-RUNTIME-064
  let(:account) { create(:account) }
  let(:owner) { create(:user, :owner, account: account) }
  let(:project) { create(:project, account: account, created_by: owner, owner: "viamin", repo: "paid") }
  let(:backend) { Containers::Backends::LocalDocker.new }
  let(:client) { instance_double(GithubClient) }
  let(:revision) { "a" * 40 }

  before do
    FeatureFlags.enable!(:prepared_review_dependency_builds, project: project)
    allow(project).to receive(:client).and_return(client)
    allow(client).to receive(:file_content).with("viamin/paid", path: "Gemfile", ref: revision).and_return("source 'https://rubygems.org'")
    allow(client).to receive(:file_content).with("viamin/paid", path: "Gemfile.lock", ref: revision).and_return("locked")
    allow(client).to receive(:file_content).with("viamin/paid", path: "bin/install-temporal-build-tools", ref: revision).and_raise(GithubClient::NotFoundError.new("absent"))
    allow(client).to receive(:contents).with("viamin/paid", path: "vendor", ref: revision).and_return([])
    allow(backend).to receive(:get_image).and_return(instance_double(Docker::Image, id: "sha256:#{'b' * 64}", info: { "Architecture" => "arm64" }))
    allow(backend).to receive_messages(system_info: { "MemTotal" => 32.gigabytes, "NCPU" => 8, "PaidHostMemAvailable" => 16.gigabytes }, list_containers: [])
    allow(backend).to receive(:backing_storage_observation) { { scope: "verified", available_bytes: 20.gigabytes, observed_at: Time.current } }
  end

  context "when rechecking a scheduler-admitted image" do
    let(:reservation) do
      create(:execution_reservation,
        review_dependency_build: create(:review_dependency_build, project: project, user: owner))
    end
    let(:observed_agent_bytes) { 3.gigabytes }
    let(:fresh_sample) { true }
    let(:admitted_snapshot) do
      instance_double(Capacity::DockerSnapshot::Snapshot,
        fresh?: fresh_sample, degraded?: false, backing_storage_available?: true,
        backing_storage_available_bytes: 16.gigabytes, available_memory_bytes: 2.gigabytes,
        to_run_admission_h: { agent_memory_bytes: observed_agent_bytes })
    end

    before do
      FeatureFlags.enable!(:central_execution_admission, project: project)
      reservation.update!(state: "waiting")
      reservation.update!(state: "admitted", admitted_at: Time.current, dispatch_job_id: SecureRandom.uuid)
      create(:agent_run, project: project, status: "running", container_host: "local",
        external_metadata: { "requested_resources" => {
          "cpu_quota" => 100_000, "memory_bytes" => 4.gigabytes, "disk_bytes" => 1.gigabyte
        } })
      allow(backend).to receive(:system_info).and_return(
        { "MemTotal" => 32.gigabytes, "NCPU" => 8, "PaidHostMemAvailable" => 5.gigabytes })
      allow(Capacity::DockerSnapshot).to receive(:call).and_return(admitted_snapshot)
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-009
    it "rechecks remaining growth without reserving observed usage and the admitted image twice" do
      expect do
        described_class.ensure_capacity!(project: project, user: owner, backend: backend,
          already_admitted: true, execution_reservation: reservation)
      end.not_to raise_error
    end

    context "when agent usage is unobserved" do
      let(:observed_agent_bytes) { 0 }

      # @spec EXECUTION-ADMISSION-003
      it "retains the full unobserved growth reserve" do
        expect do
          described_class.ensure_capacity!(project: project, user: owner, backend: backend,
            already_admitted: true, execution_reservation: reservation)
        end.to raise_error(described_class::DeferredError)
      end
    end

    context "when the observation is stale" do
      let(:fresh_sample) { false }

      # @spec EXECUTION-ADMISSION-003
      it "does not use stale observed usage to release headroom" do
        expect do
          described_class.ensure_capacity!(project: project, user: owner, backend: backend,
            already_admitted: true, execution_reservation: reservation)
        end.to raise_error(described_class::DeferredError)
      end
    end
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

  # @spec CONTAINER-RUNTIME-065
  it "reserves a fresh approved envelope without renewing a spent historical build" do
    spent = described_class.call(project: project, user: owner, revision: revision, backend: backend)
    old_limits = ReviewDependencyBuild::LIMITS.merge("memory_bytes" => 2.gigabytes, "timeout_seconds" => 1800)
    old_recipe = Digest::SHA256.hexdigest(
      File.read(Rails.root.join("app/services/review_dependency_images/build.rb")) +
      File.read(Rails.root.join("app/services/review_dependency_images/manifest.rb")) + JSON.generate(old_limits)
    )
    old_manifest = ReviewDependencyImages::Manifest.new(spent.manifest.merge("recipe" => old_recipe))
    spent.update!(status: "failed", dependency_key: old_manifest.key, manifest: old_manifest.data,
      started_at: 35.minutes.ago, completed_at: 5.minutes.ago,
      receipt: spent.receipt.merge("limits" => old_limits, "attempt_consumed" => true, "cleanup_verified" => true))
    history = spent.attributes

    fresh = nil
    expect {
      fresh = described_class.call(project: project, user: owner, revision: revision, backend: backend)
    }.to change(ReviewDependencyBuild, :count).by(1)

    expect(fresh.id).not_to eq(spent.id)
    expect(fresh.receipt.fetch("limits")).to include("memory_bytes" => 3.gigabytes, "timeout_seconds" => 2700)
    expect(fresh.receipt["attempt_consumed"]).to be(false)
    expect(spent.reload.attributes).to eq(history)
    expect(BuildReviewDependencyImageJob).to have_been_enqueued.with(fresh.id).once
  end

  # @spec CONTAINER-RUNTIME-069
  it "returns the persisted deferral when execution completes during enqueueing" do
    allow(BuildReviewDependencyImageJob).to receive(:perform_later) do |build_id|
      build = ReviewDependencyBuild.find(build_id)
      build.update!(status: "deferred", receipt: build.receipt.merge(
        "attempt_consumed" => false, "cleanup_verified" => true,
        "failure" => "capacity_deferred_before_execution"))
      BuildReviewDependencyImageJob.new(build_id)
    end

    result = described_class.call(project: project, user: owner, revision: revision, backend: backend)

    expect(result.status).to eq("deferred")
    expect(result.receipt).to include("attempt_consumed" => false, "cleanup_verified" => true,
      "failure" => "capacity_deferred_before_execution")
  end

  it "refuses a disabled pilot before fetching source" do
    FeatureFlags.disable!(:prepared_review_dependency_builds, project: project)
    expect { described_class.call(project: project, user: owner, revision: revision, backend: backend) }.to raise_error(ArgumentError, /disabled/)
    expect(backend).not_to have_received(:get_image)
  end

  it "prepares without enabling review selection" do # @spec CONTAINER-RUNTIME-071
    expect(FeatureFlags.enabled?(:prepared_review_dependencies, project: project)).to be(false)
    result = described_class.call(project: project, user: owner, revision: revision, backend: backend)
    expect(result.status).to eq("queued")
    expect(FeatureFlags.enabled?(:prepared_review_dependencies, project: project)).to be(false)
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

  it "retains an enqueue failure as unspent and requires an explicit request to requeue" do
    allow(BuildReviewDependencyImageJob).to receive(:perform_later).and_raise(ActiveJob::EnqueueError, "queue unavailable")
    expect {
      described_class.call(project: project, user: owner, revision: revision, backend: backend)
    }.to raise_error(ActiveJob::EnqueueError)
    record = ReviewDependencyBuild.sole
    expect(record.status).to eq("deferred")
    expect(record.receipt).to include("attempt_consumed" => false, "cleanup_verified" => true, "failure" => "enqueue_failed")
    allow(BuildReviewDependencyImageJob).to receive(:perform_later).and_call_original
    expect(described_class.call(project: project, user: owner, revision: revision, backend: backend).id).to eq(record.id)
    expect(record.reload.status).to eq("queued")
    expect(record.receipt).not_to include("failure", "error_class", "error_message", "cleanup_verified")
    expect(record.receipt.fetch("deferrals").last.fetch("reason")).to eq("queue unavailable")
  end

  it "does not leave a reservation queued when the adapter rejects enqueueing" do
    allow(BuildReviewDependencyImageJob).to receive(:perform_later).and_return(false)
    expect {
      described_class.call(project: project, user: owner, revision: revision, backend: backend)
    }.to raise_error(ActiveJob::EnqueueError)
    expect(ReviewDependencyBuild.sole.status).to eq("deferred")
  end

  it "accepts and hashes a vendored path dependency with CRLF lock metadata" do
    entry = Data.define(:path, :type)
    allow(client).to receive(:file_content).with("viamin/paid", path: "Gemfile.lock", ref: revision)
      .and_return("PATH\r\n  remote: vendor/ferrum\r\n  specs:\r\n    ferrum (1.0)\r\n")
    allow(client).to receive(:contents).with("viamin/paid", path: "vendor", ref: revision)
      .and_return([ entry.new(path: "vendor/ferrum", type: "dir") ])
    allow(client).to receive(:contents).with("viamin/paid", path: "vendor/ferrum", ref: revision)
      .and_return([ entry.new(path: "vendor/ferrum/ferrum.gemspec", type: "file") ])
    allow(client).to receive(:file_content).with("viamin/paid", path: "vendor/ferrum/ferrum.gemspec", ref: revision).and_return("gemspec bytes")
    record = described_class.call(project: project, user: owner, revision: revision, backend: backend)
    expect(record.manifest.fetch("inputs")).to include("vendor/ferrum/ferrum.gemspec" => Digest::SHA256.hexdigest("gemspec bytes"))
  end

  [ "../shared", "/tmp/shared", "vendor/../shared" ].each do |path|
    it "rejects an unhashed path dependency at #{path} before queueing" do
      allow(client).to receive(:file_content).with("viamin/paid", path: "Gemfile.lock", ref: revision)
        .and_return("PATH\n  remote: #{path}\n  specs:\n    local (1.0)\n")
      expect {
        described_class.call(project: project, user: owner, revision: revision, backend: backend)
      }.to raise_error(ArgumentError, /path dependency/)
      expect(ReviewDependencyBuild.count).to eq(0)
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
    end
  end

  it "defers while normal queue admission owns the shared capacity lock" do
    key = ProcessRunQueueJob::ADVISORY_LOCK_KEY
    connection = PG.connect(ActiveRecord::Base.connection.raw_connection.conninfo_hash.compact_blank)
    connection.exec("SELECT pg_advisory_lock(#{key})")
    expect {
      described_class.call(project: project, user: owner, revision: revision, backend: backend)
    }.to raise_error(described_class::DeferredError, /admission.*busy/)
    expect(ReviewDependencyBuild.count).to eq(0)
  ensure
    connection&.exec("SELECT pg_advisory_unlock(#{key})")
    connection&.close
  end

  context "with central execution admission enabled" do
    let!(:running_agent) { create(:agent_run, :running, project: project, container_host: backend.identifier) }

    before do
      FeatureFlags.enable!(:central_execution_admission, project: project)
      owner.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 10, max_parallel_agents_per_project: 1)
    end

    # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-009
    it "persists an approved request while the project's execution slot is occupied" do
      record = nil
      expect {
        record = described_class.call(project: project, user: owner, revision: revision, backend: backend)
      }.not_to raise_error

      expect(ReviewDependencyBuild.count).to eq(1)
      expect(record&.status).to eq("pending_admission")
      expect(record&.receipt).to include("attempt_consumed" => false, "limits" => ReviewDependencyBuild::LIMITS)
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
      expect(owner.settings.reload.max_parallel_agents_per_project).to eq(1)
      reservation = record.execution_reservations.sole
      expect(reservation).to have_attributes(state: "requested", kind: "review_dependency_image",
        cpu_quota: 100_000, memory_bytes: 3.gigabytes, execution_timeout_seconds: 2700)
      expect(reservation.request_expires_at).to eq(reservation.requested_at + 1.hour)
    end

    # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-009
    it "keeps repeated pending requests on one unspent source attempt" do
      first = second = nil
      expect {
        first = described_class.call(project: project, user: owner, revision: revision, backend: backend)
        second = described_class.call(project: project, user: owner, revision: revision, backend: backend)
      }.not_to raise_error

      expect(ReviewDependencyBuild.count).to eq(1)
      expect(first&.id).to eq(second&.id)
      expect(first&.status).to eq("pending_admission")
      expect(ExecutionReservation.count).to eq(1)
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
    end

    # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-010
    it "keeps a converted project on the scheduler path after the flag is disabled" do
      first = described_class.call(project: project, user: owner, revision: revision, backend: backend)
      expiry = first.execution_reservations.sole.request_expires_at
      FeatureFlags.disable!(:central_execution_admission, project: project)
      allow(client).to receive(:file_content).with("viamin/paid", path: "Gemfile", ref: revision)
        .and_return("changed dependency inputs")

      second = described_class.call(project: project, user: owner, revision: revision, backend: backend)

      expect(second.id).not_to eq(first.id)
      expect(second.status).to eq("pending_admission")
      expect(first.execution_reservations.sole.request_expires_at).to eq(expiry)
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
    end

    # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-009
    it "persists the request without waiting for the scheduler's admission lock" do
      key = ProcessRunQueueJob::ADVISORY_LOCK_KEY
      connection = PG.connect(ActiveRecord::Base.connection.raw_connection.conninfo_hash.compact_blank)
      connection.exec("SELECT pg_advisory_lock(#{key})")

      expect {
        described_class.call(project: project, user: owner, revision: revision, backend: backend)
      }.not_to raise_error

      expect(ReviewDependencyBuild.count).to eq(1)
      expect(ReviewDependencyBuild.first&.status).to eq("pending_admission")
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
    ensure
      connection&.exec("SELECT pg_advisory_unlock(#{key})")
      connection&.close
    end

    # @spec EXECUTION-ADMISSION-009
    it "leaves admission and delivery to the scheduler even when capacity is immediately available" do
      running_agent.update!(status: "completed", completed_at: Time.current)

      record = described_class.call(project: project, user: owner, revision: revision, backend: backend)

      expect(record.status).to eq("pending_admission")
      expect(ReviewDependencyBuild.active_count).to eq(0)
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
    end
  end
end
