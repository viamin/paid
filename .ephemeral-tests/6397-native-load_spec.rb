# frozen_string_literal: true

require "rails_helper"

# Never-merge hosted diagnostic; an empty selection is not a passing regression.
RSpec.configuration.fail_if_no_examples = true

RSpec.describe ReviewDependencyImages::Verify do # @spec CONTAINER-RUNTIME-068
  let(:record) { create(:review_dependency_build, status: "succeeded", receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" }) }
  let(:image) { create(:agent_image, architecture: "arm64", account: record.account, provenance: { "review_dependencies" => record.manifest }) }
  let(:service) { instance_double(Containers::Provision) }
  let(:run) do
    pr = create(:issue, :pull_request, project: record.project)
    create(:agent_run, project: record.project, issue: pr, goal: "review", source_pull_request_number: pr.github_number,
      external_metadata: { ReviewDependencyImages::Selection::KEY => ReviewDependencyImages::Selection.for_review(project: record.project, image_id: image.id) })
  end

  before do
    FeatureFlags.enable!(:prepared_review_dependencies, project: record.project)
    record.update!(agent_image: image)
    allow(service).to receive_messages(
      container: instance_double(Docker::Container, info: { "Image" => record.receipt["local_image_id"], "Config" => { "User" => "agent" } }),
      execute: Containers::Provision::Result.success(exit_code: 0)
    )
  end

  it "checks dependencies within a short bound and records capability separately from tests" do
    described_class.call(run: run, container_service: service)
    expect(run.reload.external_metadata["review_dependency_capability"]).to include("status" => "available", "exit_code" => 0)
    expect(service).to have_received(:execute).with(array_including("ruby", "-e"), timeout: 30, stream: false)
  end

  it "stops a failed actual check without another installation attempt" do
    allow(service).to receive(:execute).and_return(Containers::Provision::Result.success(exit_code: 1))
    expect { described_class.call(run: run, container_service: service) }.to raise_error(ReviewDependencyImages::Selection::UnavailableError)
    expect(run.reload.external_metadata["review_dependency_capability"]["status"]).to eq("unavailable")
    expect(service).to have_received(:execute).once
  end

  it "rejects an actual root container before executing repository commands" do
    allow(service).to receive(:container).and_return(instance_double(Docker::Container, info: { "Image" => record.receipt["local_image_id"], "Config" => { "User" => "0" } }))
    expect { described_class.call(run: run, container_service: service) }.to raise_error(ArgumentError, /nonroot/)
    expect(service).not_to have_received(:execute)
  end

  it "records an unavailable environment when inspecting the selected container fails" do
    allow(service).to receive(:container).and_raise(Docker::Error::NotFoundError, "container disappeared")

    expect { described_class.call(run: run, container_service: service) }
      .to raise_error(ReviewDependencyImages::Selection::UnavailableError)

    expect(run.reload.external_metadata["review_dependency_capability"]).to include("status" => "unavailable")
    expect(service).not_to have_received(:execute)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-003
  context "when the selector supplied a native closeout snapshot" do
    before do
      selected = run.external_metadata.fetch(ReviewDependencyImages::Selection::KEY).merge("selection_mode" => "closeout")
      allow(ReviewDependencyImages::Selection).to receive(:current!).with(run).and_return(selected)
    end

    it "rejects a missing native dependency even when frozen bundle checking passes" do
      allow(service).to receive(:execute).and_return(
        Containers::Provision::Result.success(exit_code: 0), Containers::Provision::Result.success(exit_code: 1)
      )

      expect { described_class.call(run:, container_service: service) }
        .to raise_error(ReviewDependencyImages::Selection::UnavailableError, /native/i)
      expect(run.reload.external_metadata["review_dependency_capability"])
        .to include("status" => "unavailable", "native_load_exit_code" => 1)
    end

    it "loads native SDK, parser and harness under frozen settings before reporting capability" do
      described_class.call(run:, container_service: service)

      expect(service).to have_received(:execute).with(
        array_including("bundle", "exec", "ruby", "-rtemporalio/worker", "-rpg_query", "-ragent_harness"),
        timeout: 30, stream: false, env: hash_including("BUNDLE_FROZEN" => "true", "BUNDLE_GEMFILE" => "Gemfile")
      )
      expect(run.reload.external_metadata["review_dependency_capability"])
        .to include("status" => "available", "native_load_exit_code" => 0)
    end
  end
end
