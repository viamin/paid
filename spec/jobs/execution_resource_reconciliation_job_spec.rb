# frozen_string_literal: true

require "rails_helper"

# @spec CONTAINER-RUNTIME-035
# @spec CONTAINER-RUNTIME-036
RSpec.describe ExecutionResourceReconciliationJob do
  let(:job) { described_class.new }
  let(:runner_type) { "fake_runner" }
  let(:runner_class) do
    Class.new do
      def resource_kind = "container"
      def supports_tag_reconciliation? = true
      def list_resources_by_tags(tags:, resource_kind: nil) = []
      def cleanup_resource(resource:, force: false); end
    end
  end
  let(:runner) do
    instance_double(
      runner_class,
      resource_kind: "container",
      supports_tag_reconciliation?: true,
      list_resources_by_tags: [],
      cleanup_resource: nil
    )
  end
  let(:ownership_tags) do
    {
      "paid.account_id" => project.account_id.to_s,
      "paid.project_id" => project.id.to_s,
      "paid.run_id" => finished_run.id.to_s,
      "paid.created_at" => Time.current.utc.iso8601
    }
  end
  let(:managed_resource) do
    ExecutionRunners::ManagedResource.new(
      runner_type: runner_type,
      resource_kind: "container",
      identifier: "orphan-123",
      host: "cloud-a",
      ownership_tags: ownership_tags,
      metadata: {}
    )
  end
  let(:project) { create(:project) }
  let(:finished_run) { create(:agent_run, :completed, project: project) }

  before do
    allow(ExecutionRunners).to receive(:reconciliation_runners).and_return([ runner ])
    allow(ExecutionRunners).to receive(:for_type).with(runner_type).and_return(runner)
    allow(ExecutionRunners).to receive(:for_type).with("local_docker").and_call_original
  end

  def create_cleanup_request(provider_resource_id:)
    create(
      :execution_resource_cleanup,
      cleanup_project: project,
      agent_run: finished_run,
      runner_type: runner_type,
      resource_kind: "container",
      provider_resource_id: provider_resource_id,
      provider_resource_host: "cloud-a",
      ownership_tags: ownership_tags,
      next_attempt_at: 1.minute.ago
    )
  end

  def expect_pending_attempt(cleanup, attempts:)
    expect(cleanup.reload.status).to eq("pending")
    expect(cleanup.attempts).to eq(attempts)
  end

  it "discovers tagged orphan resources and cleans them up" do
    allow(runner).to receive(:list_resources_by_tags).and_return([ managed_resource ])

    job.perform

    cleanup = ExecutionResourceCleanup.order(:id).last
    expect(cleanup).to be_present
    expect(cleanup.status).to eq("completed")
    expect(runner).to have_received(:cleanup_resource).with(resource: managed_resource, force: true)
  end

  it "cleans up crash-window orphan intents whose handle was never persisted" do
    intent = create(
      :provisioning_intent,
      project: project,
      agent_run: finished_run,
      account: project.account,
      runner_type: runner_type,
      status: "created",
      provider_resource_id: "crash-window-1",
      provider_resource_host: "cloud-a",
      ownership_tags: ownership_tags
    )

    expect do
      job.perform
    end.to change(ExecutionResourceCleanup, :count).by(1)

    expect(runner).to have_received(:cleanup_resource).with(
      resource: have_attributes(identifier: "crash-window-1", host: "cloud-a"),
      force: true
    )
    expect(intent.reload.reconciled_at).to be_present
    expect(intent.status).to eq("failed")
  end

  it "retries transient cleanup failures via the durable queue and succeeds on the third pass" do
    call_count = 0
    allow(runner).to receive(:cleanup_resource) do
      call_count += 1
      raise ExecutionRunners::ProvisionError, "provider unavailable" if call_count < 3
    end

    freeze_time do
      create_cleanup_request(provider_resource_id: "retry-me")

      job.perform
      cleanup = ExecutionResourceCleanup.order(:id).last
      expect_pending_attempt(cleanup, attempts: 1)

      travel 6.minutes
      job.perform
      expect_pending_attempt(cleanup, attempts: 2)

      travel 16.minutes
      job.perform

      expect(cleanup.reload.status).to eq("completed")
      expect(call_count).to eq(3)
    end
  end

  context "with legacy execution resources" do
    let(:backend) { instance_double(Containers::Backends::Base) }
    let!(:legacy_resource) do
      create(:execution_resource, project: project, account: project.account,
        agent_run: finished_run, host: "remote-a", state: "cleanup_pending",
        cleanup_attempts: 3, next_cleanup_at: 1.hour.ago,
        last_cleanup_error: "volume in use", last_cleanup_error_class: "Docker::Error::ConflictError")
    end

    before do
      finished_run.update!(container_host: nil, external_metadata: { "planned_container_host" => "remote-a" })
      allow(Containers).to receive(:backend_for).with("remote-a").and_return(backend)
      allow(backend).to receive(:get_container).and_raise(Docker::Error::NotFoundError)
      allow(backend).to receive(:get_volume).and_raise(Docker::Error::NotFoundError)
    end

    it "reconciles provider-missing legacy resources after the owner completes" do
      job.perform

      expect(backend).to have_received(:get_volume).with("paid-workspace-#{finished_run.id}", host: "remote-a")
      expect(legacy_resource.reload).to be_cleaned
      expect(legacy_resource.last_cleanup_error).to be_nil
      expect(legacy_resource.next_cleanup_at).to be_nil
    end

    it "preserves a missing legacy resource while its owner is running" do
      finished_run.update!(status: "running")

      job.perform

      expect(legacy_resource.reload).to be_cleanup_pending
      expect(backend).not_to have_received(:get_volume)
    end

    it "skips rate-limited owners without consuming the legacy cleanup limit" do
      stub_const("ExecutionResourceReconciliationJob::LEGACY_CLEANUP_BATCH_SIZE", 1)
      finished_run.update!(status: "rate_limited")
      other_run = create(:agent_run, :completed, project: project, container_host: nil,
        external_metadata: { "planned_container_host" => "remote-a" })
      other_resource = create(:execution_resource, project: project, account: project.account, agent_run: other_run,
        host: "remote-a", state: "cleanup_pending", next_cleanup_at: 1.hour.ago)

      job.perform

      expect(legacy_resource.reload).to be_cleanup_pending
      expect(other_resource.reload).to be_cleaned
    end

    it "preserves legacy resources retained for diagnostics" do
      finished_run.update!(container_retained_until: 1.hour.from_now)

      job.perform

      expect(legacy_resource.reload).to be_cleanup_pending
      expect(backend).not_to have_received(:get_volume)
    end

    it "does not reconcile legacy rows before their retry deadline" do
      legacy_resource.update!(next_cleanup_at: 1.hour.from_now)

      job.perform

      expect(legacy_resource.reload).to be_cleanup_pending
      expect(backend).not_to have_received(:get_volume)
    end

    it "preserves failure evidence and backoff when the volume remains in use" do
      allow(backend).to receive(:get_volume).and_raise(Docker::Error::ConflictError, "volume in use")

      job.perform

      expect(legacy_resource.reload).to be_cleanup_pending
      expect(legacy_resource.cleanup_attempts).to eq(4)
      expect(legacy_resource.last_cleanup_error_class).to eq("Docker::Error::ConflictError")
      expect(legacy_resource.next_cleanup_at).to be > Time.current
    end

    it "does not probe a different host when the owning run has lost its routing provenance" do
      finished_run.update!(external_metadata: {})

      job.perform

      expect(legacy_resource.reload).to be_cleanup_pending
      expect(backend).not_to have_received(:get_volume)
    end

    it "preserves ownerless legacy records for investigation" do
      legacy_resource.update!(agent_run: nil)

      job.perform

      expect(legacy_resource.reload).to be_cleanup_pending
      expect(backend).not_to have_received(:get_volume)
    end

    it "leaves standalone workspace records outside the environment janitor's scope" do
      legacy_resource.update!(resource_type: "workspace")

      job.perform

      expect(legacy_resource.reload).to be_cleanup_pending
      expect(backend).not_to have_received(:get_volume)
    end

    it "does not repeat cleanup after the legacy record is reconciled" do
      2.times { job.perform }

      expect(legacy_resource.reload).to be_cleaned
      expect(backend).to have_received(:get_volume).once
    end

    it "does not send another provider's resource to the Docker janitor" do
      legacy_resource.update!(runner_type: "other_provider")

      job.perform

      expect(legacy_resource.reload).to be_cleanup_pending
      expect(backend).not_to have_received(:get_volume)
    end

    it "rechecks host provenance after acquiring the owning run's lock" do
      change_at_owner_lock do
        finished_run.update_columns(external_metadata: { "planned_container_host" => "other-host" })
      end

      job.send(:retry_legacy_cleanup, legacy_resource)

      expect(legacy_resource.reload).to be_cleanup_pending
      expect(backend).not_to have_received(:get_volume)
    end

    it "rechecks a concurrently extended retry deadline under the owner lock" do
      change_at_owner_lock { legacy_resource.update_columns(next_cleanup_at: 1.hour.from_now) }

      job.send(:retry_legacy_cleanup, legacy_resource)

      expect(legacy_resource.reload).to be_cleanup_pending
      expect(backend).not_to have_received(:get_volume)
    end

    it "preserves a resource reactivated before the owning run is locked" do
      change_at_owner_lock { legacy_resource.update_columns(state: "active") }

      job.send(:retry_legacy_cleanup, legacy_resource)

      expect(legacy_resource.reload).to be_active
      expect(backend).not_to have_received(:get_volume)
    end

    it "records durable backoff when the janitor raises a non-Docker failure" do
      allow(AgentRunResourceJanitorJob).to receive(:perform_now).and_raise(StandardError, "backend unavailable")

      job.perform

      expect(legacy_resource.reload.cleanup_attempts).to eq(4)
      expect(legacy_resource.last_cleanup_error_class).to eq("StandardError")
      expect(legacy_resource.next_cleanup_at).to be > Time.current
    end

    it "does not hide a job deadline as an ordinary cleanup failure" do
      allow(AgentRunResourceJanitorJob).to receive(:perform_now).and_raise(ApplicationJob::PerformTimeoutError)

      expect { job.perform }.to raise_error(ApplicationJob::PerformTimeoutError)
      expect(legacy_resource.reload.cleanup_attempts).to eq(3)
    end

    it "preserves a different container now assigned to the run" do
      finished_run.update!(container_id: "new-container", container_host: "remote-a")

      job.perform

      expect(finished_run.reload.container_id).to eq("new-container")
      expect(backend).not_to have_received(:get_container)
      expect(legacy_resource.reload).to be_cleanup_pending
    end

    it "removes the recorded container even after the run's direct reference was cleared" do
      container = instance_double(Docker::Container)
      allow(backend).to receive(:get_container).with(legacy_resource.identifier).and_return(container)
      allow(backend).to receive_messages(stop_container: nil, delete_container: nil)

      job.perform

      expect(backend).to have_received(:stop_container).with(container, timeout: 10)
      expect(backend).to have_received(:delete_container).with(container, force: true, v: true)
      expect(legacy_resource.reload).to be_cleaned
    end

    it "holds the resource ledger lock before querying Docker" do
      locked_during_cleanup = false
      allow(backend).to receive(:get_container) do
        locked_during_cleanup = ActiveRecord::Base.connection.select_value(<<~SQL)
          SELECT EXISTS (
            SELECT 1 FROM pg_locks WHERE pid = pg_backend_pid()
              AND relation = 'execution_resources'::regclass AND mode = 'RowShareLock'
          )
        SQL
        raise Docker::Error::NotFoundError
      end

      job.perform

      expect(locked_during_cleanup).to be(true)
      expect(legacy_resource.reload).to be_cleaned
    end

    it "bounds legacy cleanup attempts without replacing modern reconciliation" do
      stub_const("ExecutionResourceReconciliationJob::LEGACY_CLEANUP_BATCH_SIZE", 1)
      other_run = create(:agent_run, :completed, project: project, container_host: nil,
        external_metadata: { "planned_container_host" => "remote-a" })
      other_resource = create(:execution_resource, project: project, account: project.account, agent_run: other_run,
        host: "remote-a", state: "cleanup_pending", next_cleanup_at: 1.hour.ago)
      modern_cleanup = create_cleanup_request(provider_resource_id: "modern-alongside-legacy")

      job.perform

      expect(legacy_resource.reload).to be_cleaned
      expect(other_resource.reload).to be_cleanup_pending
      expect(modern_cleanup.reload.status).to eq("completed")
    end

    it "retries legacy cleanup when modern provider discovery fails and still reports the error" do
      allow(ExecutionRunners::ResourceReconciler).to receive(:call).and_raise(StandardError, "provider unavailable")

      expect { job.perform }.to raise_error(StandardError, "provider unavailable")
      expect(legacy_resource.reload).to be_cleaned
    end

    it "does not start legacy cleanup after a modern reconciliation deadline" do
      allow(ExecutionRunners::ResourceReconciler).to receive(:call).and_raise(ApplicationJob::PerformTimeoutError)

      expect { job.perform }.to raise_error(ApplicationJob::PerformTimeoutError)
      expect(backend).not_to have_received(:get_container)
      expect(legacy_resource.reload).to be_cleanup_pending
    end

    it "skips a busy or removed owner without querying Docker" do
      allow(finished_run).to receive(:with_lock).with("FOR UPDATE SKIP LOCKED")
        .and_raise(ActiveRecord::RecordNotFound)

      expect(job.send(:retry_legacy_cleanup, legacy_resource)).to be(false)
      expect(legacy_resource.reload).to be_cleanup_pending
      expect(backend).not_to have_received(:get_container)
    end

    def change_at_owner_lock
      allow(finished_run).to receive(:with_lock).and_wrap_original do |lock, *arguments, &operation|
        yield
        lock.call(*arguments, &operation)
      end
    end
  end
end
