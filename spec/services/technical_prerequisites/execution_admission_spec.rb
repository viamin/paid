# frozen_string_literal: true

require "rails_helper"

RSpec.describe TechnicalPrerequisites::ExecutionAdmission do
  let(:run) do
    create(:agent_run, synthetic: true, agent_type: "internal_agent",
      goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL, base_commit_sha: "a" * 40,
      external_metadata: { "retained" => "evidence", TechnicalPrerequisites::RECIPE_KEY => { "command" => "true" } })
  end

  # @spec CONTAINER-RUNTIME-027
  it "records whether the admitted native request came from a workload" do
    request = { cpu_quota: 200_000, memory_bytes: 3.gigabytes, disk_bytes: 2.gigabytes, profile: "small" }
    run.update!(external_metadata: run.external_metadata.merge("requested_resources" => { "profile" => "small" }))

    described_class.dispatch(agent_run: run, host: "remote", requested_resources: request)

    expect(run.reload.external_metadata["requested_resources"]).to eq(request.stringify_keys.merge("workload_requested" => true))
    expect(Capacity::RequestedResources.for_agent_run(run)[:memory_bytes]).to eq(3.gigabytes)
  end

  # @spec CONTAINER-RUNTIME-027
  it "marks an admitted native default snapshot as not workload-requested" do
    request = { cpu_quota: 200_000, memory_bytes: 3.gigabytes, disk_bytes: 2.gigabytes }

    described_class.dispatch(agent_run: run, host: "remote", requested_resources: request)

    expect(run.reload.external_metadata["requested_resources"]).to eq(request.stringify_keys.merge("workload_requested" => false))
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "reserves the selected host and durably enqueues the same native identity" do
    expect { described_class.dispatch(agent_run: run, host: "remote") }
      .to have_enqueued_job(TechnicalPrerequisiteValidationJob).with(run.id, kind_of(String))

    expect(run.reload).to have_attributes(status: "running", started_at: nil, container_host: nil,
      temporal_workflow_id: nil)
    expect(run.external_metadata).to include("retained" => "evidence", "planned_container_host" => "remote")
    expect(run.external_metadata.dig(described_class::DISPATCH_KEY, "state")).to eq("queued")
    expect(AgentRun.capacity_inflight_for_host("remote").where(id: run.id)).to exist
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "does not enqueue another delivery for an already reserved run" do
    described_class.dispatch(agent_run: run, host: "local")

    expect { described_class.dispatch(agent_run: run, host: "local") }
      .not_to have_enqueued_job(TechnicalPrerequisiteValidationJob)
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "rolls back the reservation when enqueue fails inside a surrounding transaction" do
    run
    allow(TechnicalPrerequisiteValidationJob).to receive(:perform_later)
      .and_raise(ActiveJob::EnqueueError, "fixture enqueue failure")

    AgentRun.transaction do
      expect { described_class.dispatch(agent_run: run, host: "local") }.to raise_error(ActiveJob::EnqueueError)
      expect(run.reload).to have_attributes(status: "queued", started_at: nil, provisioning_started_at: nil)
      expect(run.external_metadata).not_to have_key(described_class::DISPATCH_KEY)
      expect(run.external_metadata).not_to have_key("planned_container_host")
    end
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "consumes its dispatch once and rejects an unrelated delivery identity" do
    described_class.dispatch(agent_run: run, host: "local")
    identifier = run.external_metadata.fetch(described_class::DISPATCH_KEY).fetch("id")

    run.with_lock do
      expect(described_class.claim(agent_run: run, dispatch_id: "superseded")).to be(false)
      expect(run.started_at).to be_nil
      expect(described_class.claim(agent_run: run, dispatch_id: identifier)).to be(true)
      expect(described_class.claim(agent_run: run, dispatch_id: identifier)).to be(false)
    end
    expect(run.reload.started_at).to be_present
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "releases an unexecuted reservation without changing the reviewed inputs or allowance" do
    inputs = run.attributes.slice("base_commit_sha", "trigger_type", "pr_followup_count", "closeout_verification_generation")
    described_class.dispatch(agent_run: run, host: "local")
    identifier = run.external_metadata.fetch(described_class::DISPATCH_KEY).fetch("id")

    run.with_lock { described_class.defer(agent_run: run, dispatch_id: identifier, reason: "project authority is paused") }

    expect(run.reload).to have_attributes(status: "queued", started_at: nil, provisioning_started_at: nil)
    expect(run.attributes.slice(*inputs.keys)).to eq(inputs)
    expect(run.external_metadata).to include("retained" => "evidence", TechnicalPrerequisites::RECIPE_KEY => { "command" => "true" })
    expect(run.external_metadata).not_to have_key(described_class::DISPATCH_KEY)
    expect(run.external_metadata).not_to have_key("planned_container_host")
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "does not reserve a run cancelled after candidate selection" do
    candidate = AgentRun.find(run.id)
    run.update!(status: "cancelled", completed_at: Time.current)

    expect { described_class.dispatch(agent_run: candidate, host: "local") }
      .not_to have_enqueued_job(TechnicalPrerequisiteValidationJob)
    expect(run.reload.status).to eq("cancelled")
  end

  # @spec PARTIAL-CLOSEOUT-067
  it "does not treat an unrelated synthetic operation as native queue work" do
    preview = create(:agent_run, synthetic: true)

    expect { described_class.dispatch(agent_run: preview, host: "local") }
      .to raise_error(ArgumentError, "Not a native queue run")
    expect(preview.reload.status).to eq("queued")
  end
end
