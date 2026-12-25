# frozen_string_literal: true

require "rails_helper"

RSpec.describe ServiceContainer do
  # @spec CONTAINER-RUNTIME-058
  describe "host-scoped runtimes" do
    it "retains an active consumer after the project link is removed" do
      source = create(:service_container)
      project = create(:project, account: source.account)
      project.service_containers << source
      runtime = create(:service_container, account: source.account,
        source_service_container_id: source.id, runtime_host: "remote")
      create(:agent_run, :running, project: project, service_container_ids: [ runtime.id ])
      project.project_service_containers.destroy_all

      expect(runtime.capacity_inflight_agent_run_count).to eq(1)
    end

    it "offers configured services without their host runtimes" do
      source = create(:service_container)
      create(:service_container, account: source.account,
        source_service_container_id: source.id, runtime_host: "remote")

      expect(described_class.configured_services.where(account: source.account)).to eq([ source ])
    end

    it "rejects a runtime source from another account" do
      source = create(:service_container)
      runtime = build(:service_container, source_service_container_id: source.id, runtime_host: "remote")

      expect(runtime).to be_invalid
      expect(runtime.errors[:source_service_container]).to include("must belong to the same account")
    end

    it "enforces the source account boundary in PostgreSQL" do
      source = create(:service_container)
      runtime = build(:service_container, source_service_container_id: source.id, runtime_host: "remote")

      expect do
        described_class.transaction(requires_new: true) { runtime.save!(validate: false) }
      end.to raise_error(ActiveRecord::InvalidForeignKey)
    end

    it "enforces one runtime per source and host in PostgreSQL" do
      source = create(:service_container)
      attributes = { account: source.account, source_service_container_id: source.id, runtime_host: "remote" }
      create(:service_container, **attributes)

      expect do
        described_class.transaction(requires_new: true) { create(:service_container, **attributes) }
      end.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it "counts consumers through the source project's service configuration" do
      source = create(:service_container)
      project = create(:project, account: source.account)
      project.service_containers << source
      runtime = create(:service_container, account: source.account,
        source_service_container_id: source.id, runtime_host: "remote")
      create(:agent_run, :running, project: project, service_container_ids: [ runtime.id ])

      expect(runtime.capacity_inflight_agent_run_count).to eq(1)
    end

    it "preserves the source while runtime records reference it" do
      source = create(:service_container)
      create(:service_container, account: source.account,
        source_service_container_id: source.id, runtime_host: "remote")

      expect(source.destroy).to be(false)
      expect(source.errors[:base]).to be_present
    end

    # @spec CONTAINER-RUNTIME-058
    it "removes dependent runtimes before configured services during account collection teardown" do
      source = create(:service_container)
      runtime = create(:service_container, account: source.account,
        source_service_container_id: source.id, runtime_host: "remote")

      source.account.service_containers.destroy_all

      expect(described_class.where(id: [ source.id, runtime.id ])).to be_empty
    end
  end

  describe "associations" do
    it { is_expected.to have_many(:project_service_containers).dependent(:destroy) }
    it { is_expected.to have_many(:projects).through(:project_service_containers) }
  end

  describe "validations" do
    subject { build(:service_container) }

    it { is_expected.to validate_presence_of(:image) }
    it { is_expected.to validate_presence_of(:name) }
    it { is_expected.to validate_uniqueness_of(:name).scoped_to(:account_id) }
    it { is_expected.to validate_presence_of(:port) }

    it { is_expected.to validate_numericality_of(:port).only_integer.is_greater_than(0).is_less_than(65_536) }

    it "validates status inclusion" do
      container = build(:service_container, status: "invalid")
      expect(container).not_to be_valid
      expect(container.errors[:status]).to be_present
    end

    it "validates image is in allowlist" do
      admin = create(:user, :admin)
      create(:user_setting, user: admin, allowed_service_images: [ "postgres:16" ])
      container = build(:service_container, image: "malicious:latest")
      expect(container).not_to be_valid
      expect(container.errors[:image]).to include("is not in the allowed service images list")
    end

    it "allows images in the allowlist" do
      admin = create(:user, :admin)
      create(:user_setting, user: admin, allowed_service_images: [ "postgres:16" ])
      container = build(:service_container, image: "postgres:16")
      expect(container).to be_valid
    end

    it "allows the same name in different accounts" do
      create(:service_container, name: "postgres")
      container = build(:service_container, name: "postgres")

      expect(container).to be_valid
    end
  end

  describe "scopes" do
    it ".running returns only running containers" do
      running = create(:service_container, :running)
      stopped = create(:service_container, status: "stopped")

      expect(described_class.running).to include(running)
      expect(described_class.running).not_to include(stopped)
    end

    it ".stopped returns only stopped containers" do
      running = create(:service_container, :running)
      stopped = create(:service_container, status: "stopped")

      expect(described_class.stopped).to include(stopped)
      expect(described_class.stopped).not_to include(running)
    end
  end

  describe "#running?" do
    it "returns true when status is running" do
      container = build(:service_container, status: "running")
      expect(container.running?).to be true
    end

    it "returns false when status is not running" do
      container = build(:service_container, status: "stopped")
      expect(container.running?).to be false
    end
  end

  describe "#docker_host" do
    # @spec CONTAINER-RUNTIME-004
    it "retains host identity for a stopped host-scoped runtime" do
      service_container = build(:service_container, runtime_host: "hetzner-trial", container_host: nil)

      expect(service_container.docker_host).to eq("hetzner-trial")
    end

    it "returns the persisted host when present" do
      service_container = build(:service_container, container_host: "elguapo")

      expect(service_container.docker_host).to eq("elguapo")
    end

    it "returns nil when the persisted host is blank" do
      service_container = build(:service_container, container_host: "")

      expect(service_container.docker_host).to be_nil
    end
  end

  describe "#docker_backend" do
    it "routes to the backend for the persisted host" do
      service_container = build(:service_container, container_host: "elguapo")
      backend = instance_double(Containers::Backends::Base)

      allow(Containers).to receive(:backend_for).with("elguapo").and_return(backend)

      expect(service_container.docker_backend).to eq(backend)
    end
  end

  describe "readiness re-evaluation" do
    # @spec PROJECT-READINESS-006
    it "queues a readiness evaluation for associated projects when the name changes" do
      service_container = create(:service_container)
      project = create(:project, account: service_container.account)
      create(:project_service_container, project: project, service_container: service_container)

      expect { service_container.update!(name: "renamed-redis") }
        .to have_enqueued_job(EvaluateProjectReadinessJob).with(project.id)
    end

    it "does not queue a readiness evaluation for unrelated updates" do
      service_container = create(:service_container)
      project = create(:project, account: service_container.account)
      create(:project_service_container, project: project, service_container: service_container)

      expect { service_container.update!(status: "running") }
        .not_to have_enqueued_job(EvaluateProjectReadinessJob)
    end
  end

  describe "#capacity_inflight_agent_run_count" do
    it "counts running agent runs referencing this container" do
      service_container = create(:service_container)
      project = create(:project)
      create(:project_service_container, project: project, service_container: service_container)

      issue = create(:issue, project: project)
      create(:agent_run, :running, project: project, issue: issue,
        service_container_ids: [ service_container.id ])
      create(:agent_run, :completed, project: project, issue: issue,
        service_container_ids: [ service_container.id ])

      expect(service_container.capacity_inflight_agent_run_count).to eq(1)
    end

    it "counts claimed queued runs referencing this container" do
      service_container = create(:service_container)
      project = create(:project)
      create(:project_service_container, project: project, service_container: service_container)

      issue = create(:issue, project: project)
      create(:agent_run, status: "queued", temporal_workflow_id: "workflow-123", project: project, issue: issue,
        service_container_ids: [ service_container.id ])

      expect(service_container.capacity_inflight_agent_run_count).to eq(1)
    end

    it "returns 0 when no in-flight capacity runs reference this container" do
      service_container = create(:service_container)
      expect(service_container.capacity_inflight_agent_run_count).to eq(0)
    end

    it "excludes the given agent run from the count" do
      service_container = create(:service_container)
      project = create(:project)
      create(:project_service_container, project: project, service_container: service_container)

      excluded_run = create(:agent_run, :running, project: project, issue: create(:issue, project: project),
        service_container_ids: [ service_container.id ])
      other_run = create(:agent_run, :running, project: project, issue: create(:issue, project: project),
        service_container_ids: [ service_container.id ])

      expect(service_container.capacity_inflight_agent_run_count(excluding: excluded_run)).to eq(1)
      expect(service_container.capacity_inflight_agent_run_count(excluding: other_run)).to eq(1)
    end
  end
end
