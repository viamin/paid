# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe TechnicalPrerequisiteValidationJob do
  include NativeQueueSpecHelpers
  # @spec PARTIAL-CLOSEOUT-059
  let(:agent_run) do
    create(:agent_run, :queued, project:, goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL, base_commit_sha: "a" * 40, synthetic: true,
      external_metadata: {
        "technical_prerequisite_validation" => {
          "requirement_id" => 1, "requirement_name" => "audit", "command" => "bin/audit", "source_run_id" => 1
        }
      })
  end
  let(:project) { create(:project) }

  before do
    allow(TechnicalPrerequisites::CapabilityInspection).to receive(:call).and_return(
      TechnicalPrerequisites::CapabilityInspection::Result.new(host: "local", compatible_hosts: [ "local" ],
        failures: {}, requirements_error: nil, tool_sidecars_enabled: false, setup_action: nil))
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "wakes the main queue and executes only its durable handoff once" do
    original = agent_run.external_metadata.deep_dup
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call).and_return(validation_result("completed"))

    expect { described_class.perform_now(agent_run.id) }.to have_enqueued_job(ProcessRunQueueJob)
    expect(agent_run.reload).to have_attributes(status: "queued", started_at: nil, provisioning_started_at: nil)
    expect(agent_run.external_metadata.fetch(TechnicalPrerequisites::RECIPE_KEY)).to eq(original.fetch(TechnicalPrerequisites::RECIPE_KEY))
    expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)

    perform_validation(agent_run)
    perform_validation(agent_run)

    expect(agent_run.reload.status).to eq("completed")
    expect(TechnicalPrerequisites::ValidateExecution).to have_received(:call).once
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "rechecks human authorization after waiting for main-queue admission" do
    issue = create(:issue, project:)
    identifier = "representative-environment-v1"
    grant_authorization(issue, identifier)
    metadata = agent_run.external_metadata.deep_dup
    metadata.fetch(TechnicalPrerequisites::RECIPE_KEY)["technical_authorization_id"] = identifier
    agent_run.update!(issue:, external_metadata: metadata)
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)

    described_class.perform_now(agent_run.id)
    expect(agent_run.reload.status).to eq("queued")

    create(:issue, :pull_request, project:, parent_issue: issue, github_state: "closed", pr_review_phase: "merged")
    perform_validation(agent_run)

    expect(agent_run.reload.status).to eq("failed")
    expect(agent_run.error_message).to include("authorization changed or expired")
    expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
  end

  context "with project-revision admission" do
    let(:operator) { create(:user, :owner, account: project.account) }
    let(:requirement) { create(:pre_commit_requirement, project:, account: project.account, run_before_commit: false) }
    let(:project_validation) do
      TechnicalPrerequisites::StartProjectValidation.call(project:, issue: create(:issue, project:), actor: operator,
        requirement:, revision: "a" * 40, criterion: "Reviewed fixture behavior").agent_run
    end

    before do
      allow(TechnicalPrerequisites::ValidateExecution).to receive(:call).and_return(validation_result("completed"))
    end

    # @spec PARTIAL-CLOSEOUT-067
    it "executes an authorized project-revision check without a source run" do
      perform_validation(project_validation)

      expect(project_validation.reload.status).to eq("completed")
      expect(TechnicalPrerequisites::ValidateExecution).to have_received(:call).once
    end

    # @spec PARTIAL-CLOSEOUT-067
    it "refuses execution when the initiating operator loses project permission while queued" do
      described_class.perform_now(project_validation.id)
      expect(project_validation.reload.status).to eq("queued")

      operator.account_memberships.find_by!(account: project.account).update!(role: :viewer)
      perform_validation(project_validation)

      expect(project_validation.reload.status).to eq("failed")
      expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
    end

    # @spec PARTIAL-CLOSEOUT-067
    it "does not substitute a project owner for a missing initiating operator" do
      project_validation.update!(initiating_user: nil)

      perform_validation(project_validation)

      expect(project_validation.reload.status).to eq("failed")
      expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
    end
  end

  context "with local-snapshot admission" do
    let(:operator) { create(:user, :owner, account: project.account) }
    let(:requirement) { create(:pre_commit_requirement, project:, account: project.account, run_before_commit: false) }
    let(:patch) { "diff --git a/lib/example.rb b/lib/example.rb\n--- a/lib/example.rb\n+++ b/lib/example.rb\n@@ -1 +1 @@\n-old\n+new\n" }
    let(:snapshot_validation) do
      TechnicalPrerequisites::StartLocalSnapshotValidation.call(project:, issue: create(:issue, project:), actor: operator,
        requirement:, parent_revision: "a" * 40, patch:, patch_sha256: Digest::SHA256.hexdigest(patch),
        criterion: "Reviewed fixture behavior").agent_run
    end

    before do
      allow(project.client).to receive(:commit).and_return(OpenStruct.new(sha: "a" * 40))
    end

    # @spec PARTIAL-CLOSEOUT-072
    it "refuses execution when the initiating operator loses project permission while queued" do
      allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
      described_class.perform_now(snapshot_validation.id)
      expect(snapshot_validation.reload.status).to eq("queued")

      operator.account_memberships.find_by!(account: project.account).update!(role: :viewer)
      perform_validation(snapshot_validation)

      expect(snapshot_validation.reload.status).to eq("failed")
      expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
    end
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "does not execute a validation cancelled while waiting for main-queue admission" do
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
    described_class.perform_now(agent_run.id)
    expect(agent_run.reload.status).to eq("queued")

    agent_run.update!(status: "cancelled", completed_at: Time.current)
    perform_validation(agent_run)

    expect(agent_run.reload.status).to eq("cancelled")
    expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "leaves the run queued while another connection holds the scheduler lock" do
    parameters = ActiveRecord::Base.connection.raw_connection.conninfo_hash.symbolize_keys
      .slice(:host, :port, :dbname, :user, :password).merge(connect_timeout: 5)
    holder = PG.connect(parameters)
    holder.exec("SELECT pg_advisory_lock(#{ProcessRunQueueJob::ADVISORY_LOCK_KEY})")
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call).and_return(validation_result("completed"))

    described_class.perform_now(agent_run.id)

    expect(agent_run.reload.status).to eq("queued")
    expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
  ensure
    holder&.exec("SELECT pg_advisory_unlock(#{ProcessRunQueueJob::ADVISORY_LOCK_KEY})")
    holder&.finish
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "reserves the inspected host before executing" do
    allow(TechnicalPrerequisites::CapabilityInspection).to receive(:call).and_return(
      TechnicalPrerequisites::CapabilityInspection::Result.new(host: "remote", compatible_hosts: [ "remote" ],
        failures: {}, requirements_error: nil, tool_sidecars_enabled: false, setup_action: nil))
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call) do |agent_run:, **|
      expect(agent_run.reload).to have_attributes(status: "running", container_host: nil)
      expect(agent_run.provisioning_started_at).to be_present
      expect(AgentRun.capacity_inflight_for_host("remote").where(id: agent_run.id)).to exist
      expect(AgentRun.capacity_inflight_for_host("local").where(id: agent_run.id)).not_to exist
      validation_result("completed")
    end

    perform_validation(agent_run, host: "remote")

    expect(agent_run.reload.external_metadata.dig("technical_prerequisite_capacity", "host")).to eq("remote")
  end

  it "executes the snapshotted limit rather than the executor default" do
    metadata = agent_run.external_metadata.deep_dup
    metadata.fetch(TechnicalPrerequisites::RECIPE_KEY)["native_timeout_seconds"] = 600
    agent_run.update!(external_metadata: metadata)
    expect(TechnicalPrerequisites::ValidateExecution).to receive(:call)
      .with(agent_run:, native_command: "bin/audit", native_timeout_seconds: 600)
      .and_return(validation_result("completed"))

    perform_validation(agent_run)
  end

  # @spec PARTIAL-CLOSEOUT-059
  it "rejects a floating-point persisted default before host inspection" do
    metadata = agent_run.external_metadata.deep_dup
    metadata.fetch(TechnicalPrerequisites::RECIPE_KEY)["native_timeout_seconds"] = 300.0
    agent_run.update!(external_metadata: metadata)
    expect(Containers::BackendScheduler).not_to receive(:call)

    expect { perform_validation(agent_run) }.to raise_error(ArgumentError, /native execution limit/i)
    expect(agent_run.reload.status).to eq("failed")
  end


  def perform_validation(run, host: "local")
    dispatch_id = native_dispatch_id(run, host:)
    described_class.perform_now(run.id, dispatch_id)
  end

  def validation_result(status, evidence = {})
    TechnicalPrerequisites::ValidateExecution::Result.new(status:, evidence:, setup_action: nil)
  end

  def grant_authorization(issue, identifier)
    revision = TechnicalPrerequisites::Authorization.source_revision_for(issue)
    occurrence = { "identity" => "authorization-occurrence", "technical_authorization_id" => identifier,
                   "source_revision" => revision, "source_issue_number" => issue.github_number }
    create(:notification, account: project.account, subject: issue,
      source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, metadata: {
        "prerequisites" => [ occurrence ], "evidence_submissions" => [ {
          "prerequisite_identity" => occurrence["identity"], "source_revision" => revision,
          "outcome" => "sufficient"
        } ] })
  end

  # @spec PARTIAL-CLOSEOUT-032
  it "uses a bounded low-priority worker for isolated network and container execution" do
    expect(described_class.queue_name).to eq("within_5_minutes")
    expect(described_class.perform_timeout).to eq(20.minutes.to_i)
    expect(TechnicalPrerequisites::ValidateExecution::COMMAND_TIMEOUT).to eq(5.minutes)
  end

  # @spec PARTIAL-CLOSEOUT-032
  it "completes the run when the validation succeeds" do
    expect(TechnicalPrerequisites::ValidateExecution).to receive(:call) do
      expect(Current.account).to eq(project.account)
      validation_result("completed")
    end

    perform_validation(agent_run)

    expect(agent_run.reload.status).to eq("completed")
    expect(agent_run.completed_at).to be_present
    expect(agent_run.error_message).to be_nil
  end

  # @spec PARTIAL-CLOSEOUT-032
  it "executes a non-performance validation while the project scheduler is paused" do
    project.update!(scheduler_paused_at: Time.current)
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call).and_return(validation_result("completed"))

    perform_validation(agent_run)

    expect(agent_run.reload.status).to eq("completed")
    expect(TechnicalPrerequisites::ValidateExecution).to have_received(:call).with(
      agent_run:, native_command: "bin/audit"
    )
  end

  # @spec PARTIAL-CLOSEOUT-032
  it "marks the run failed with the recorded validation error" do
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
      .and_return(validation_result("failed", { "error" => "analyzer exited 3" }))

    perform_validation(agent_run)

    expect(agent_run.reload.status).to eq("failed")
    expect(agent_run.error_message).to eq("analyzer exited 3")
  end

  # @spec PARTIAL-CLOSEOUT-032
  it "does not overwrite a run the operator cancelled while the validation ran" do
    agent_run.update!(status: "cancelled", completed_at: Time.current)
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call).and_return(validation_result("completed"))

    perform_validation(agent_run)

    expect(agent_run.reload.status).to eq("cancelled")
  end

  # @spec PARTIAL-CLOSEOUT-032
  it "does not re-execute a run that already reached a terminal state" do
    agent_run.update!(status: "failed", completed_at: Time.current)
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)

    perform_validation(agent_run)

    expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
  end

  # @spec PARTIAL-CLOSEOUT-032
  it "records the failure and re-raises when the validation raises" do
    issue = create(:issue, project:)
    agent_run.update!(issue:)
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
      .and_raise(Containers::Provision::Error, "no container provisioned")
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    expect { perform_validation(agent_run) }.to raise_error(Containers::Provision::Error)

    expect(agent_run.reload.status).to eq("failed")
    expect(agent_run.error_message).to eq("no container provisioned")
    expect(PartialCloseouts::AutoAudit).to have_received(:call).with(issue:)
  end

  # @spec PARTIAL-CLOSEOUT-042
  it "schedules the acceptance audit after a terminal performance measurement" do
    issue = create(:issue, project:)
    agent_run.update!(issue:, external_metadata: {
      "technical_prerequisite_validation" => {
        "requirement_id" => 1, "requirement_name" => "measure", "command" => "bin/measure", "source_run_id" => 1,
        "performance_measurement" => { "samples" => 2 }
      }
    })
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call).and_return(validation_result("completed"))
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    perform_validation(agent_run)

    expect(agent_run.reload.status).to eq("completed")
    expect(PartialCloseouts::AutoAudit).to have_received(:call).with(issue:)
  end

  # @spec PARTIAL-CLOSEOUT-050
  it "schedules the deduplicated acceptance-audit handoff after a terminal native check" do
    issue = create(:issue, project:)
    agent_run.update!(issue:)
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call).and_return(validation_result("failed", { "error" => "exit 1" }))
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    perform_validation(agent_run)

    expect(agent_run.reload.status).to eq("failed")
    expect(PartialCloseouts::AutoAudit).to have_received(:call).with(issue:)
  end

  # @spec PARTIAL-CLOSEOUT-050
  it "refuses execution when queued-run authorization is stale at job start" do
    issue = create(:issue, project:)
    identifier = "representative-environment-v1"
    grant_authorization(issue, identifier)
    agent_run.update!(issue:, external_metadata: {
      "technical_prerequisite_validation" => {
        "requirement_id" => 1, "requirement_name" => "audit", "command" => "bin/audit",
        "source_run_id" => 1, "technical_authorization_id" => identifier
      }
    })
    create(:issue, :pull_request, project:, parent_issue: issue, github_state: "closed", pr_review_phase: "merged")
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    perform_validation(agent_run)

    expect(agent_run.reload).to have_attributes(
      status: "failed",
      error_message: "Human authorization changed or expired; authorize the current technical validation inputs before retrying."
    )
    expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
    expect(PartialCloseouts::AutoAudit).to have_received(:call).with(issue:)
  end

  # @spec PARTIAL-CLOSEOUT-042
  it "fails a queued performance measurement when the project scheduler is paused before it starts" do
    issue = create(:issue, project:)
    agent_run.update!(issue:, external_metadata: {
      "technical_prerequisite_validation" => {
        "requirement_id" => 1, "requirement_name" => "measure", "command" => "bin/measure", "source_run_id" => 1,
        "performance_measurement" => { "samples" => 2 }
      }
    })
    project.update!(scheduler_paused_at: Time.current)
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call)
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    perform_validation(agent_run)

    expect(agent_run.reload).to have_attributes(
      status: "failed", error_message: "Project scheduling is paused; resume it before running performance measurement."
    )
    expect(TechnicalPrerequisites::ValidateExecution).not_to have_received(:call)
    expect(PartialCloseouts::AutoAudit).to have_received(:call).with(issue:)
  end

  # @spec PARTIAL-CLOSEOUT-042
  it "keeps the terminal measurement status when audit scheduling fails" do
    issue = create(:issue, project:)
    agent_run.update!(issue:, external_metadata: {
      "technical_prerequisite_validation" => {
        "requirement_id" => 1, "requirement_name" => "measure", "command" => "bin/measure", "source_run_id" => 1,
        "performance_measurement" => { "samples" => 2 }
      }
    })
    allow(TechnicalPrerequisites::ValidateExecution).to receive(:call).and_return(validation_result("completed"))
    allow(PartialCloseouts::AutoAudit).to receive(:call)
      .and_raise(ActiveRecord::RecordNotUnique, "concurrent continuation request")

    expect { perform_validation(agent_run) }.to raise_error(ActiveRecord::RecordNotUnique)

    expect(agent_run.reload.status).to eq("completed")
    expect(agent_run.completed_at).to be_present

    allow(PartialCloseouts::AutoAudit).to receive(:call).and_return(nil)
    perform_validation(agent_run)

    expect(PartialCloseouts::AutoAudit).to have_received(:call).with(issue:).twice
    expect(TechnicalPrerequisites::ValidateExecution).to have_received(:call).once
  end

  # @spec PARTIAL-CLOSEOUT-042
  it "does not hand a cancelled terminal measurement to the acceptance audit" do
    issue = create(:issue, project:)
    agent_run.update!(status: "cancelled", completed_at: Time.current, issue:, external_metadata: {
      "technical_prerequisite_validation" => {
        "requirement_id" => 1, "requirement_name" => "measure", "command" => "bin/measure", "source_run_id" => 1,
        "performance_measurement" => { "samples" => 2 }
      }
    })
    allow(PartialCloseouts::AutoAudit).to receive(:call)

    perform_validation(agent_run)

    expect(PartialCloseouts::AutoAudit).not_to have_received(:call)
  end
end
