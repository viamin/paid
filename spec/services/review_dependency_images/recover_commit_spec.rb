# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Prepared image commit recovery" do # rubocop:disable RSpec/DescribeClass
  # @spec CONTAINER-RUNTIME-072
  let(:build) do
    create(:review_dependency_build, status: "failed", container_id: "owned-container",
      started_at: 2.minutes.ago, completed_at: 30.seconds.ago,
      receipt: { "limits" => ReviewDependencyBuild::LIMITS, "attempt_consumed" => true,
        "cleanup_verified" => true, "ownership_token" => "1" * 32,
        "error_class" => "Docker::Error::TimeoutError", "error_message" => "read timeout",
        "failure" => "preparation_failed", "last_exit_code" => 0,
        "phases" => %w[native_tools network_isolation dependencies].map do |phase|
          { "phase" => phase, "exit_code" => 0, "output_complete" => true,
            "output_bytes" => 0, "output_sha256" => Digest::SHA256.hexdigest("") }
        end })
  end
  let(:backend) { Containers::Backends::LocalDocker.new }
  let(:image_id) { "sha256:#{'a' * 64}" }
  let(:base_layer) { "sha256:#{'c' * 64}" }
  let(:image_info) do
    { "Parent" => build.base_image, "Architecture" => "arm64", "Created" => 10.seconds.ago.utc.iso8601,
      "RootFS" => { "Type" => "layers", "Layers" => [ base_layer, "sha256:#{'d' * 64}" ] },
      "Config" => { "User" => "agent", "WorkingDir" => "/workspace", "Cmd" => [ "/bin/bash" ],
        "Labels" => { "dev.paid.review-dependency-build" => build.id.to_s,
          "dev.paid.review-dependency-owner" => build.receipt.fetch("ownership_token") } } }
  end
  let(:image) { instance_double(Docker::Image, id: image_id, info: image_info) }
  let(:base) do
    instance_double(Docker::Image, id: build.base_image,
      info: { "Architecture" => "arm64", "RootFS" => { "Type" => "layers", "Layers" => [ base_layer ] }, "Config" => {} })
  end
  let(:manager) { Tools::ManageReviewDependencyImage.new(user: build.user, session: nil) }

  before do
    build.update!(dependency_key: ReviewDependencyImages::Manifest.new(build.manifest).key)
    FeatureFlags.enable!(:prepared_review_dependency_builds, project: build.project)
    allow(Containers).to receive(:backend).and_return(backend)
    allow(backend).to receive(:list_images).and_return([ image ])
    allow(backend).to receive(:get_image).with(build.base_image).and_return(base)
    allow(backend).to receive(:get_image).with(image_id).and_return(image)
    allow(backend).to receive(:get_container).with(build.container_id).and_raise(Docker::Error::NotFoundError)
    %i[create_container start_container exec_in_container commit_container delete_container build_image pull_image].each do |operation|
      allow(backend).to receive(operation) { raise "Unexpected resource mutation: #{operation}" }
    end
  end

  def recover(confirmed: true)
    manager.call(project_id: build.project_id, action: "recover_commit", build_id: build.id, confirmed: confirmed)
  end

  it "recovers one verified late commit while retaining the failed history and spent attempt" do
    original = build.reload.attributes.slice("started_at", "completed_at", "receipt")

    result = recover

    expect(result[:status]).to eq("succeeded")
    expect(build.reload.attributes.slice("started_at", "completed_at")).to eq(original.except("receipt"))
    expect(build.receipt).to include(original.fetch("receipt"))
    expect(build.receipt).to include("local_image_id" => image_id, "build_exit_code" => 0)
    expect(build.receipt.fetch("commit_recovery")).to include("previous_status" => "failed", "image_id" => image_id)
    expect(build.agent_image).to be_nil
    expect(FeatureFlags.enabled?(:prepared_review_dependencies, project: build.project)).to be(false)
    expect { recover }.not_to change { build.reload.receipt }
  end

  it "requires explicit confirmation before inspecting images" do
    expect(backend).not_to receive(:list_images)
    expect { recover(confirmed: false) }.to raise_error(ArgumentError, /Confirmation/)
  end

  it "requires the preparation guard" do
    FeatureFlags.disable!(:prepared_review_dependency_builds, project: build.project)
    expect(backend).not_to receive(:list_images)
    expect { recover }.to raise_error(ArgumentError, /disabled/)
  end

  it "refuses production recovery" do
    allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("production"))
    expect { recover }.to raise_error(ArgumentError, /development/)
  end

  it "refuses other non-development deployment environments" do
    allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("staging"))
    expect { recover }.to raise_error(ArgumentError, /development/)
  end

  it "refuses members before inspecting images" do
    member = create(:user, :member, account: build.account)
    tool = Tools::ManageReviewDependencyImage.new(user: member, session: nil)
    expect(backend).not_to receive(:list_images)
    expect { tool.call(project_id: build.project_id, action: "recover_commit", build_id: build.id, confirmed: true) }
      .to raise_error(Pundit::NotAuthorizedError)
  end

  it "does not recover another project's build" do
    other = create(:project, account: build.account, created_by: build.user)
    expect(backend).not_to receive(:list_images)
    expect { manager.call(project_id: other.id, action: "recover_commit", build_id: build.id, confirmed: true) }
      .to raise_error(ActiveRecord::RecordNotFound)
  end

  it "refuses missing limits or timestamps rather than using a new allowance" do
    receipt = build.receipt.deep_dup
    build.update!(receipt: receipt.except("limits"))
    expect { recover }.to raise_error(ArgumentError, /receipt/)
    build.update!(receipt: receipt.merge("limits" => { "timeout_seconds" => 0 }))
    expect { recover }.to raise_error(ArgumentError, /receipt/)
    build.update!(receipt: receipt, started_at: nil)
    expect { recover }.to raise_error(ArgumentError, /receipt/)
  end

  it "refuses an unspent or unclean receipt" do
    build.update!(receipt: build.receipt.merge("attempt_consumed" => false))
    expect { recover }.to raise_error(ArgumentError, /receipt/)
    build.update!(receipt: build.receipt.merge("attempt_consumed" => true, "cleanup_verified" => false))
    expect { recover }.to raise_error(ArgumentError, /receipt/)
  end

  it "refuses incomplete older attempts even when an image exists" do
    build.update!(receipt: build.receipt.merge("phases" => build.receipt["phases"].first(2)))
    expect { recover }.to raise_error(ArgumentError, /phase/)
  end

  it "refuses a partial output or nonzero phase" do
    phases = build.receipt.fetch("phases")
    phases.last["output_complete"] = false
    build.update!(receipt: build.receipt.merge("phases" => phases))
    expect { recover }.to raise_error(ArgumentError, /phase/)
    phases.last.merge!("output_complete" => true, "exit_code" => 1)
    build.update!(receipt: build.receipt.merge("phases" => phases))
    expect { recover }.to raise_error(ArgumentError, /phase/)
  end

  it "refuses other failure categories" do
    build.update!(receipt: build.receipt.merge("error_class" => "ArgumentError"))
    expect { recover }.to raise_error(ArgumentError, /receipt/)
  end

  it "requires daemon-confirmed removal of the original container" do
    allow(backend).to receive(:get_container).and_return(instance_double(Docker::Container))
    expect { recover }.to raise_error(ArgumentError, /container/)
  end

  it "refuses missing or ambiguous images" do
    allow(backend).to receive(:list_images).and_return([])
    expect { recover }.to raise_error(ArgumentError, /unique/)
    allow(backend).to receive(:list_images).and_return([ image, instance_double(Docker::Image, id: "sha256:#{'f' * 64}") ])
    expect { recover }.to raise_error(ArgumentError, /unique/)
  end

  it "refuses mismatched ownership labels" do
    image_info["Config"]["Labels"]["dev.paid.review-dependency-owner"] = "wrong"
    expect { recover }.to raise_error(ArgumentError, /ownership/)
  end

  it "refuses an image outside the original deadline" do
    image_info["Created"] = (build.started_at + 2701).utc.iso8601
    expect { recover }.to raise_error(ArgumentError, /time/)
  end

  it "refuses an older image" do
    image_info["Created"] = (build.completed_at - 1).utc.iso8601
    expect { recover }.to raise_error(ArgumentError, /time/)
  end

  it "refuses a changed base, layer chain, architecture, or runtime config" do
    image_info["Parent"] = "sha256:#{'f' * 64}"
    expect { recover }.to raise_error(ArgumentError, /base/)
    image_info["Parent"] = build.base_image
    image_info["RootFS"]["Layers"][0] = "sha256:#{'f' * 64}"
    expect { recover }.to raise_error(ArgumentError, /layer/)
    image_info["RootFS"]["Layers"][0] = base_layer
    image_info["Architecture"] = "amd64"
    expect { recover }.to raise_error(ArgumentError, /architecture/)
    image_info["Architecture"] = "arm64"
    image_info["Config"]["User"] = "root"
    expect { recover }.to raise_error(ArgumentError, /runtime/)
  end
end
