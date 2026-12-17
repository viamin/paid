# frozen_string_literal: true

require "rails_helper"

# @spec STAGED-CLOSEOUT-ADOPTION-020 NATIVE-CLOSEOUT-VALIDATION-004
RSpec.describe CloseoutVerifications::Execute do
  include_context "with stable project"
  include NativeQueueSpecHelpers
  include PreparedCloseoutSpecHelpers

  let(:issue) { create(:issue, project:) }
  let(:agent_run) do
    create(:agent_run, :queued, project:, issue:, goal: "analyze_issue", base_commit_sha: "a" * 40,
      mcp_server_snapshot: mcp_snapshot, tool_sidecar_snapshot: [])
  end
  let(:dependency_build) do
    create(:review_dependency_build, project:, status: "succeeded",
      receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" })
  end
  let(:prepared_image) do
    create(:agent_image, account: project.account, architecture: dependency_build.manifest.fetch("architecture"),
      provenance: { "review_dependencies" => dependency_build.manifest })
  end
  let(:container) do
    instance_double(Docker::Container,
      info: { "Image" => dependency_build.receipt.fetch("local_image_id"), "Config" => { "User" => "agent" } })
  end
  let(:execution_environment) { instance_double(Containers::Provision, container:) }
  let(:git_operations) do
    instance_double(Containers::GitOperations, clone_and_checkout_pinned_commit: "a" * 40, head_sha: "a" * 40)
  end
  let(:execution_runner) do
    instance_double(ExecutionRunners::Base, provision_mcp_servers: {}, cleanup_mcp_servers: nil,
      provision_services: {}, cleanup_services: nil)
  end
  let(:mapping) do
    pin_prepared_closeout_fixture!(run: agent_run, image: prepared_image, environment_class: Rails.env.to_s,
      retry_policy: { "max_attempts" => 1, "evidence_validity" => "version_bound" })
  end
  let(:validation_executor) do
    ->(**arguments) { TechnicalPrerequisites::ValidateExecution.call(**arguments, execution_runner:) }
  end

  before do
    dependency_build.update!(agent_image: prepared_image,
      dependency_key: ReviewDependencyImages::Manifest.new(dependency_build.manifest).key)
    mapping
    agent_run.update!(status: "queued")
    allow(Containers::BackendScheduler).to receive(:call).and_return(
      Containers::BackendScheduler::Result.new(candidate_hosts: [ "local" ], requirements_error: nil,
        compatibility_failures: {}, health_failures: {}))
    allow(Containers::Provision).to receive(:reconnect).and_return(execution_environment)
    allow(Containers::GitOperations).to receive(:new).and_return(git_operations)
    allow(execution_environment).to receive(:execute).and_return(Containers::Provision::Result.success(exit_code: 0))
    allow(agent_run).to receive_messages(provision_execution_environment: nil, cleanup_execution_environment: nil)
    allow(agent_run).to receive(:execute_in_execution_environment).with("bin/check", stream: false,
      timeout: TechnicalPrerequisites::ValidateExecution::COMMAND_TIMEOUT.to_i,
      env: hash_including("BUNDLE_FROZEN" => "true"))
      .and_return(stdout: "verified native result", stderr: "", exit_code: 0)
  end

  def execute_check
    described_class.call(agent_run:, validation_executor:, dispatch_id: native_dispatch_id(agent_run))
    agent_run.reload.verification_result.fetch("closeout_verification")
  end

  def mcp_snapshot = []

  def aged_record
    travel(2.days) { CloseoutVerifications::Evidence.records_for(issue).sole }
  end

  def store_receipt(receipt)
    agent_run.update!(verification_result: agent_run.verification_result.merge(
      "closeout_verification" => receipt,
      "closeout_verification_digest" => CloseoutVerifications::Evidence.receipt_digest_for(receipt)))
  end

  it "captures and revalidates the actual verifier output with no auxiliary tools after wall-time expiry" do
    receipt = execute_check

    expect(receipt).to include("outcome" => "passed", "immutable_inputs" => include(
      "contract" => "prepared_dependencies_v1", "build_id" => dependency_build.id, "mapping_id" => mapping.id))
    expect(receipt.fetch("technical_evidence").fetch("tool_endpoints")).to be_empty
    expect(receipt.fetch("technical_evidence")).to include("mcp_identity" => [], "mcp_sidecars" => [])
    expect(receipt.fetch("technical_evidence").fetch("cleanup")).to include("completed" => true)
    expect(aged_record).to include("current" => true, "expires_at" => nil)
  end

  it "rejects a retained unrecorded tool endpoint even when its receipt digest is internally consistent" do
    receipt = execute_check.deep_dup
    receipt.fetch("technical_evidence")["tool_endpoints"] = [ { "name" => "unrecorded", "url" => "http://fixture.invalid" } ]
    store_receipt(receipt)

    expect(aged_record).to include("current" => false,
      "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
  end

  it "rejects a malformed empty scalar in place of the tool collection" do
    receipt = execute_check.deep_dup
    receipt.fetch("technical_evidence")["tool_endpoints"] = ""
    store_receipt(receipt)

    expect(aged_record).to include("current" => false,
      "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
  end

  context "with configured MCP inputs" do
    def mcp_snapshot
      [ { "name" => "fixture-mcp", "transport" => "sse", "install_type" => "docker_image", "image" => "fixture/mcp:1" } ]
    end

    it "records MCP use and leaves the native result unavailable for immutable validity" do
      receipt = execute_check

      expect(aged_record).to include("current" => false,
        "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
      expect(receipt).not_to have_key("immutable_inputs")
      expect(receipt.fetch("technical_evidence").fetch("mcp_identity")).to eq(mcp_snapshot)
    end
  end

  it "rejects legacy evidence missing MCP input records despite a consistent receipt digest" do
    receipt = execute_check.deep_dup
    receipt.fetch("technical_evidence").except!("mcp_identity", "mcp_sidecars")
    store_receipt(receipt)

    expect(aged_record).to include("current" => false,
      "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
  end

  it "revalidates project services added after the completed observation without rewriting its receipt" do
    receipt = execute_check
    create(:project_service_container, project:)

    expect(aged_record).to include("current" => false,
      "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    expect(agent_run.reload.verification_result.fetch("closeout_verification")).to eq(receipt)
  end

  it "revalidates enabled MCP requirements and restores currentness only when they no longer apply" do
    receipt = execute_check
    definition = create(:mcp_server_definition, account: project.account)
    create(:project_mcp_server, project:, mcp_server_definition: definition)

    expect(aged_record).to include("current" => false,
      "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    definition.update!(enabled: false)
    expect(aged_record).to include("current" => true)
    expect(agent_run.reload.verification_result.fetch("closeout_verification")).to eq(receipt)
  end

  it "does not invalidate an observation for a disabled MCP definition" do
    execute_check
    definition = create(:mcp_server_definition, :disabled, account: project.account)
    create(:project_mcp_server, project:, mcp_server_definition: definition)

    expect(aged_record).to include("current" => true)
  end

  it "does not confuse another project's service requirements with the observed project" do
    execute_check
    other = create(:project, account: project.account)
    create(:project_service_container, project: other)

    expect(aged_record).to include("current" => true)
  end

  it "does not confuse another project's MCP requirements with the observed project" do
    execute_check
    other = create(:project, account: project.account)
    definition = create(:mcp_server_definition, account: project.account)
    create(:project_mcp_server, project: other, mcp_server_definition: definition)

    expect(aged_record).to include("current" => true)
  end

  %w[mcp_identity mcp_sidecars].each do |key|
    it "rejects an unverified retained #{key} collection with a consistent receipt digest" do
      receipt = execute_check.deep_dup
      receipt.fetch("technical_evidence")[key] = [ "unrecorded" ]
      store_receipt(receipt)

      expect(aged_record).to include("current" => false,
        "stale_reasons" => include("immutable_inputs_unavailable_or_changed"))
    end
  end

  it "retains unavailable evidence when the actual verifier reports a missing native capability" do
    allow(execution_environment).to receive(:execute).and_return(
      Containers::Provision::Result.success(exit_code: 0), Containers::Provision::Result.success(exit_code: 1))

    receipt = execute_check

    expect(receipt).to include("outcome" => "unavailable")
    expect(receipt).not_to have_key("immutable_inputs")
    expect(agent_run).not_to have_received(:execute_in_execution_environment)
    expect(aged_record).to include("current" => false)
  end
end
