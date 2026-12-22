# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::Reconcile do
  let(:local_image_id) { "sha256:#{'c' * 64}" }
  let(:started_at) { 20.minutes.ago.change(usec: 0) }
  let(:record) do
    create(:review_dependency_build, status: "failed", started_at: started_at,
      completed_at: started_at + 1.minute, container_id: "owned-container",
      receipt: {
        "limits" => ReviewDependencyBuild::LIMITS, "ownership_token" => "e" * 32,
        "cleanup_verified" => true, "attempt_consumed" => true,
        "failure" => "preparation_failed", "error_class" => "Docker::Error::TimeoutError",
        "error_message" => "read timeout reached", "response_failed_at" => (started_at + 30.seconds).utc.iso8601(6),
        "phases" => %w[native_tools network_isolation dependencies].map do |phase|
          { "phase" => phase, "exit_code" => 0, "output_complete" => true,
            "output_sha256" => "a" * 64, "output_bytes" => 0 }
        end
      })
  end
  let(:info) do
    { "Parent" => record.base_image, "Architecture" => record.manifest.fetch("architecture"),
      "Created" => (record.completed_at + 10.seconds).utc.iso8601(9),
      "RootFS" => { "Layers" => [ "base-layer", "prepared-layer" ] },
      "Config" => { "User" => "agent", "WorkingDir" => "/workspace", "Cmd" => [ "/bin/bash" ],
        "Labels" => { "dev.paid.review-dependency-build" => record.id.to_s,
          "dev.paid.review-dependency-owner" => record.receipt.fetch("ownership_token") } } }
  end
  let(:image) { instance_double(Docker::Image, id: local_image_id, info: info) }
  let(:base_info) do
    { "Architecture" => record.manifest.fetch("architecture"),
      "RootFS" => { "Layers" => [ "base-layer" ] }, "Config" => { "Entrypoint" => nil } }
  end
  let(:base_image) { instance_double(Docker::Image, id: record.base_image, info: base_info) }
  let(:backend) { Containers::Backends::LocalDocker.new }

  before do
    record.update!(dependency_key: ReviewDependencyImages::Manifest.new(record.manifest).key)
    FeatureFlags.enable!(:prepared_review_dependency_builds, project: record.project)
    allow(Docker::Image).to receive(:get).with(local_image_id).and_return(image)
    allow(Docker::Image).to receive(:get).with(record.base_image).and_return(base_image)
    allow(Docker::Container).to receive(:get)
      .with(record.container_id, {}, instance_of(Docker::Connection))
      .and_raise(Docker::Error::NotFoundError.new("gone"))
  end

  def recover(user: record.user)
    described_class.call(build: record, user: user, backend: backend, local_image_id: local_image_id)
  end

  context "when commit succeeded before cleanup timed out" do
    before do
      record.update!(receipt: record.receipt.except("response_failed_at").merge(
        "local_image_id" => local_image_id, "build_exit_code" => 0,
        "cleanup_verified" => false, "cleanup_error_class" => "Docker::Error::TimeoutError"))
      info["Created"] = (record.started_at + 40.seconds).utc.iso8601(9)
    end

    # @spec CONTAINER-RUNTIME-079
    it "recovers the recorded image only after fresh cleanup proof" do
      original = record.receipt.deep_dup
      expect(backend).not_to receive(:commit_container)

      expect { recover }.not_to change(ReviewDependencyBuild, :count)

      expect(record.reload.status).to eq("succeeded")
      expect(record.receipt).to include("cleanup_verified" => true, "attempt_consumed" => true)
      expect(record.receipt.fetch("artifact_recovery")).to include(
        "original_receipt" => original, "actor_id" => record.user_id, "kind" => "committed_cleanup")
    end

    # @spec CONTAINER-RUNTIME-079
    it "refuses an unverified cleanup response" do
      allow(Docker::Container).to receive(:get).and_raise(Docker::Error::TimeoutError.new("unavailable"))

      expect { recover }.to raise_error(Docker::Error::TimeoutError)
      expect(record.reload.status).to eq("failed")
    end

    {
      "a different recorded digest" => { "local_image_id" => "sha256:#{'d' * 64}" },
      "a failed commit" => { "build_exit_code" => 1 },
      "a monitor failure" => { "monitor_error_class" => "ArgumentError" },
      "a monitor cleanup failure" => { "monitor_cleanup_error_class" => "Docker::Error::TimeoutError" },
      "an unrelated terminal failure" => { "error_class" => "ArgumentError" }
    }.each do |description, change|
      # @spec CONTAINER-RUNTIME-079
      it "refuses #{description}" do
        record.update!(receipt: record.receipt.merge(change))

        expect { recover }.to raise_error(ArgumentError)
        expect(record.reload.status).to eq("failed")
      end
    end

    # @spec CONTAINER-RUNTIME-079
    it "refuses an image created after the original terminal receipt" do
      info["Created"] = (record.completed_at + 1.second).utc.iso8601(9)

      expect { recover }.to raise_error(ArgumentError)
      expect(record.reload.status).to eq("failed")
    end
  end

  # @spec CONTAINER-RUNTIME-076
  it "recovers the owned late commit without a new native attempt" do
    original_receipt = record.receipt.deep_dup
    original_completed_at = record.completed_at
    %i[create_container start_container exec_in_container commit_container].each do |operation|
      expect(backend).not_to receive(operation)
    end

    expect { recover }.not_to change(ReviewDependencyBuild, :count)

    expect(record.reload.status).to eq("succeeded")
    expect(record.receipt).to include("attempt_consumed" => true, "local_image_id" => local_image_id, "build_exit_code" => 0)
    expect(record.receipt.fetch("artifact_recovery")).to include(
      "original_status" => "failed", "original_receipt" => original_receipt,
      "original_completed_at" => original_completed_at.utc.iso8601(6), "actor_id" => record.user_id)
    expect(record.account.account_activity_events.where(action: "review_dependencies.artifact_recovered").count).to eq(1)
  end

  # @spec CONTAINER-RUNTIME-076
  it "recovers an image completed after the response failure but before cleanup" do
    info["Created"] = (record.started_at + 40.seconds).utc.iso8601(9)

    recover

    expect(record.reload.status).to eq("succeeded")
  end

  # @spec CONTAINER-RUNTIME-076
  it "keeps a repeat confirmation idempotent" do
    recover
    receipt = record.reload.receipt.deep_dup

    expect { recover }.not_to change(record.account.account_activity_events, :count)
    expect(record.reload.receipt).to eq(receipt)
  end

  # @spec CONTAINER-RUNTIME-076
  it "accepts the same evidence through the confirmed project tool" do
    result = Tools::ManageReviewDependencyImage.new(user: record.user, session: nil).call(
      project_id: record.project_id, action: "reconcile", build_id: record.id,
      local_image_id: local_image_id, confirmed: true)

    expect(result).to include(build_id: record.id, status: "succeeded")
    expect(record.reload.receipt.fetch("artifact_recovery")).to include("actor_id" => record.user_id)
  end

  # @spec CONTAINER-RUNTIME-076
  it "requires explicit preparation authority" do
    member = create(:user, :member, account: record.account)

    expect { recover(user: member) }.to raise_error(Pundit::NotAuthorizedError)
    expect(record.reload.status).to eq("failed")
  end

  # @spec CONTAINER-RUNTIME-076
  it "requires preparation opt-in without preventing ordinary cleanup" do
    FeatureFlags.disable!(:prepared_review_dependency_builds, project: record.project)

    expect { recover }.to raise_error(ArgumentError, /disabled/)
    described_class.call(build: record, user: record.user, backend: backend)
    expect(record.reload.status).to eq("failed")
  end

  {
    "another build" => ->(data, _) { data["Config"]["Labels"]["dev.paid.review-dependency-build"] = "wrong" },
    "another owner" => ->(data, _) { data["Config"]["Labels"]["dev.paid.review-dependency-owner"] = "wrong" },
    "another base" => ->(data, _) { data["Parent"] = "sha256:#{'a' * 64}" },
    "another architecture" => ->(data, _) { data["Architecture"] = "unknown" },
    "a root image" => ->(data, _) { data["Config"]["User"] = "root" },
    "a pre-response-failure image" => ->(data, build) { data["Created"] = (Time.iso8601(build.receipt.fetch("response_failed_at")) - 1.second).utc.iso8601 },
    "a future image" => ->(data, _) { data["Created"] = 1.minute.from_now.utc.iso8601 },
    "an over-budget image" => ->(data, build) { data["Created"] = (build.started_at + ReviewDependencyBuild::TIMEOUT_SECONDS + 1).utc.iso8601 }
  }.each do |description, change|
    # @spec CONTAINER-RUNTIME-076
    it "rejects #{description}" do
      change.call(info, record)

      expect { recover }.to raise_error(ArgumentError, /artifact/i)
      expect(record.reload.status).to eq("failed")
    end
  end

  # @spec CONTAINER-RUNTIME-076
  it "rejects an image when the owned container is still present" do
    allow(Docker::Container).to receive(:get).and_return(instance_double(Docker::Container))

    expect { recover }.to raise_error(ArgumentError, /container.*present/i)
    expect(record.reload.status).to eq("failed")
  end

  # @spec CONTAINER-RUNTIME-076
  it "rejects an incomplete native phase" do
    record.receipt["phases"].last["output_complete"] = false
    record.save!

    expect { recover }.to raise_error(ArgumentError, /phase/i)
    expect(record.reload.status).to eq("failed")
  end

  # @spec CONTAINER-RUNTIME-076
  it "rejects a failed native phase" do
    record.receipt["phases"].last["exit_code"] = 1
    record.save!

    expect { recover }.to raise_error(ArgumentError, /phase/i)
    expect(record.reload.status).to eq("failed")
  end

  {
    "missing output digest" => { "output_sha256" => nil },
    "malformed output digest" => { "output_sha256" => "not-a-digest" },
    "missing output size" => { "output_bytes" => nil },
    "string output size" => { "output_bytes" => "0" },
    "negative output size" => { "output_bytes" => -1 },
    "over-budget output" => { "output_bytes" => ReviewDependencyImages::Build::MAX_OUTPUT_BYTES + 1 }
  }.each do |description, change|
    # @spec CONTAINER-RUNTIME-076
    it "retains the failed receipt for #{description}" do
      record.receipt["phases"].last.merge!(change)
      record.save!
      original = record.receipt.deep_dup

      expect { recover }.to raise_error(ArgumentError, /phase/i)
      expect(record.reload.status).to eq("failed")
      expect(record.receipt).to eq(original)
    end
  end

  {
    "a different base layer chain" => ->(data, _) { data["RootFS"]["Layers"] = [ "foreign-layer", "prepared-layer" ] },
    "a missing layer chain" => ->(data, _) { data.delete("RootFS") },
    "no prepared layer" => ->(data, _) { data["RootFS"]["Layers"] = [ "base-layer" ] },
    "an empty base layer chain" => ->(_, base) { base["RootFS"]["Layers"] = [] },
    "a replaced entrypoint" => ->(data, _) { data["Config"]["Entrypoint"] = [ "/unexpected" ] }
  }.each do |description, change|
    # @spec CONTAINER-RUNTIME-076
    it "refuses #{description} without changing the failed build" do
      change.call(info, base_info)
      original = record.receipt.deep_dup

      expect { recover }.to raise_error(ArgumentError, /artifact/i)
      expect(record.reload.status).to eq("failed")
      expect(record.receipt).to eq(original)
    end
  end

  # @spec CONTAINER-RUNTIME-076
  it "refuses to reinterpret another failure as a lost commit response" do
    record.update!(receipt: record.receipt.merge("error_class" => "ArgumentError"))

    expect { recover }.to raise_error(ArgumentError, /timeout/i)
    expect(record.reload.status).to eq("failed")
  end

  # @spec CONTAINER-RUNTIME-076
  it "requires the recorded commit response failure time" do
    record.update!(receipt: record.receipt.except("response_failed_at"))

    expect { recover }.to raise_error(ArgumentError, /response failure time/i)
    expect(record.reload.status).to eq("failed")
  end

  %w[cleanup_verified attempt_consumed].each do |field|
    # @spec CONTAINER-RUNTIME-076
    it "requires original #{field} evidence" do
      record.update!(receipt: record.receipt.merge(field => false))

      expect { recover }.to raise_error(ArgumentError, /attempt/i)
      expect(record.reload.status).to eq("failed")
    end
  end

  # @spec CONTAINER-RUNTIME-076
  it "rejects a different admitted execution budget" do
    record.update!(receipt: record.receipt.deep_merge("limits" => { "timeout_seconds" => 900 }))

    expect { recover }.to raise_error(ArgumentError, /limits/i)
    expect(record.reload.receipt.dig("limits", "timeout_seconds")).to eq(900)
  end

  # @spec CONTAINER-RUNTIME-076
  it "rejects duplicate phases instead of counting successes" do
    record.update!(receipt: record.receipt.merge("phases" => record.receipt["phases"] + [ record.receipt["phases"].last ]))

    expect { recover }.to raise_error(ArgumentError, /phase/i)
    expect(record.reload.status).to eq("failed")
  end

  # @spec CONTAINER-RUNTIME-076
  it "requires an immutable image digest" do
    expect do
      described_class.call(build: record, user: record.user, backend: backend, local_image_id: "paid-agent:latest")
    end.to raise_error(ArgumentError, /digest/i)
    expect(record.reload.status).to eq("failed")
  end
end
