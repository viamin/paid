# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::ServiceProvisioner do
  let(:provisioner) { described_class.new }

  # @spec CONTAINER-RUNTIME-004
  it "uses the runtime host for cleanup after active container ownership is cleared" do
    runtime = build(:service_container, runtime_host: "hetzner-trial", container_host: nil, status: "stopped")
    backend = instance_double(Containers::Backends::RemoteDocker)
    allow(Containers).to receive(:backend_for).with("hetzner-trial").and_return(backend)

    expect(provisioner.send(:resolve_backend, service_container: runtime)).to eq(backend)
  end

  def application_database_url(service_container, host, database)
    credentials = Containers::PostgresApplicationRole.credentials_for(service_container, database)
    "postgres://#{credentials[:user]}:#{credentials[:password]}@#{host}:5432/#{database}"
  end

  def running_container_info(networks:)
    {
      "State" => { "Running" => true },
      "NetworkSettings" => { "Networks" => networks }
    }
  end

  def running_docker_container(id:, networks:, json: {})
    instance_double(Docker::Container,
      id: id,
      info: running_container_info(networks: networks),
      json: json)
  end

  def stub_healthy_created_container(id)
    instance_double(Docker::Container, id: id, info: {}).tap do |container|
      allow(container).to receive_messages(
        start: nil,
        exec: [ [ "(0 rows)" ], [], 0 ],
        json: { "State" => { "Health" => { "Status" => "healthy" } } }
      )
      allow(Docker::Container).to receive(:create).and_return(container)
      allow(Docker::Container).to receive(:get).with(id).and_return(container)
    end
  end

  def hardened_container_json(provisioner:, service_container:, running: true, overrides: {})
    hardening = provisioner.send(:hardening_profile_for, service_container)

    {
      "Config" => {
        "User" => hardening[:user],
        "Labels" => {
          "paid.service_container" => "true",
          "paid.service_container_id" => service_container.id.to_s
        }
      },
      "State" => { "Running" => running },
      "HostConfig" => {
        "ReadonlyRootfs" => hardening[:readonly_rootfs],
        "CapDrop" => [ "ALL" ],
        "CapAdd" => hardening[:cap_add],
        "SecurityOpt" => [ "no-new-privileges:true" ],
        "Tmpfs" => provisioner.send(:docker_tmpfs_mounts, hardening[:tmpfs])
      }
    }.deep_merge(overrides)
  end

  def legacy_hardening_json(provisioner:, service_container:, overrides: {})
    hardened_container_json(
      provisioner: provisioner,
      service_container: service_container,
      overrides: {
        "HostConfig" => {
          "ReadonlyRootfs" => false,
          "CapDrop" => nil,
          "CapAdd" => nil,
          "SecurityOpt" => []
        }
      }.deep_merge(overrides)
    )
  end

  def stub_recreated_running_container(legacy_container:, new_container:, service_host:, legacy_json:)
    allow(Docker::Container).to receive(:get).with(legacy_container.id).and_return(legacy_container)
    allow(legacy_container).to receive_messages(
      info: running_container_info(networks: { NetworkPolicy::NETWORK_NAME => { "Aliases" => [ service_host ] } }),
      json: legacy_json,
      exec: [ [ "(0 rows)" ], [], 0 ],
      stop: nil,
      delete: nil
    )
    allow(Docker::Image).to receive(:create)
    allow(Docker::Container).to receive(:create).and_return(new_container)
    allow(new_container).to receive(:start)
    allow(provisioner).to receive(:docker_healthcheck_status).and_return(nil)
    allow(Containers::TcpHealthProbe).to receive(:open?).and_return(true)
    allow(Docker::Container).to receive(:get).with(new_container.id).and_return(new_container)
    allow(new_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])
  end

  def stub_shared_network_reuse(alive_container:, service_host:)
    agent_network = instance_double(Docker::Network, disconnect: nil)
    infra_network = instance_double(Docker::Network, connect: nil, disconnect: nil)

    allow(Docker::Container).to receive(:get).with(alive_container.id).and_return(alive_container)
    allow(Docker::Network).to receive(:get).with(NetworkPolicy::NETWORK_NAME).and_return(agent_network)
    allow(Docker::Network).to receive(:get).with(NetworkPolicy::INFRA_NETWORK_NAME).and_return(infra_network)
    allow(alive_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])

    [ agent_network, infra_network ]
  end

  def stub_legacy_conflict_recreate(service_host:, running_container:, new_container:, legacy_json:)
    call_count = 0

    allow(Docker::Image).to receive(:create)
    allow(Docker::Container).to receive(:create) do
      call_count += 1
      raise Docker::Error::ConflictError, "Conflict. The container name is already in use" if call_count == 1

      new_container
    end
    allow(Docker::Container).to receive(:get).with(service_host).and_return(running_container)
    allow(running_container).to receive_messages(json: legacy_json, stop: nil, delete: nil)
    allow(new_container).to receive(:start)
    allow(provisioner).to receive(:docker_healthcheck_status).and_return(nil)
    allow(Containers::TcpHealthProbe).to receive(:open?).and_return(true)
    allow(Docker::Container).to receive(:get).with(new_container.id).and_return(new_container)
    allow(new_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])
  end

  def stub_legacy_conflict_adopt(service_host:, running_container:, legacy_json:)
    allow(Docker::Image).to receive(:create)
    allow(Docker::Container).to receive(:create)
      .and_raise(Docker::Error::ConflictError, "Conflict. The container name is already in use")
    allow(Docker::Container).to receive(:get).with(service_host).and_return(running_container)
    allow(running_container).to receive_messages(json: legacy_json, stop: nil, delete: nil)
    allow(Docker::Container).to receive(:get).with(running_container.id).and_return(running_container)
    allow(running_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])
    allow(provisioner).to receive(:docker_healthcheck_status).and_return(nil)
    allow(Containers::TcpHealthProbe).to receive(:open?).and_return(true)
  end

  def stub_postgres_container_start(container_id)
    docker_container = instance_double(Docker::Container, id: container_id, info: {})
    allow(Docker::Image).to receive(:create)
    allow(Docker::Container).to receive(:create).and_return(docker_container)
    allow(docker_container).to receive(:start)
    allow(provisioner).to receive(:docker_healthcheck_status).and_return(nil)
    allow(Containers::TcpHealthProbe).to receive(:open?).and_return(true)
    allow(Docker::Container).to receive(:get).with(container_id).and_return(docker_container)
    allow(docker_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])
  end

  def custom_hardening_env
    {
      "PAID_SERVICE_HARDENING" => {
        "readonly_rootfs" => true,
        "user" => "1000:1000",
        "cap_add" => [ "NET_BIND_SERVICE" ],
        "tmpfs" => {
          "/var/lib/custom" => { "size" => 65_536, "mode" => "0750", "uid" => 1000, "gid" => 1000 }
        }
      },
      "APP_MODE" => "test"
    }
  end

  def expect_postgres_service_snapshot!(agent_run:, service_container:, service_host:, expected_db:)
    expect(agent_run.service_declaration_snapshot).to eq(
      "container_ids" => [ service_container.id ],
      "declarations" => [
        {
          "name" => "test-postgres",
          "image" => "postgres:16",
          "port" => 5432,
          "env" => { "DATABASE_URL" => application_database_url(service_container, service_host, expected_db) },
          "type" => "database"
        }
      ]
    )
  end

  describe "#provision" do
    let(:project) { create(:project) }
    let(:issue) { create(:issue, project: project) }
    let(:agent_run) { create(:agent_run, project: project, issue: issue) }

    before do
      allow(Containers::Provision).to receive(:ensure_network!)
    end

    context "when project has no service containers" do
      it "returns empty hash" do
        # @spec CONTAINER-RUNTIME-004
        result = provisioner.provision(agent_run)
        expect(result).to eq({})
      end

      it "does not update agent run" do
        provisioner.provision(agent_run)
        agent_run.reload
        expect(agent_run.service_container_ids).to eq([])
        expect(agent_run.service_environment).to eq({})
      end
    end

    # @spec CONTAINER-RUNTIME-058
    it "provisions a separate remote runtime while preserving the local service" do
      source = create(:service_container, :redis, :running, account: project.account)
      project.service_containers << source
      agent_run.update!(container_host: "remote")
      backend = instance_double(Containers::Backends::RemoteDocker, identifier: "remote")
      allow(Containers).to receive(:backend_for).with("remote").and_return(backend)
      provisioned = []
      allow(provisioner).to receive(:ensure_running!) { |sc, **| provisioned << sc }

      result = provisioner.provision(agent_run)

      runtime = ServiceContainer.find(agent_run.reload.service_container_ids.sole)
      expect(runtime.id).not_to eq(source.id)
      expect(runtime).to have_attributes(source_service_container_id: source.id, runtime_host: "remote")
      expect(source.reload).to have_attributes(container_host: "local", status: "running")
      expect(provisioned.map(&:id)).to eq([ runtime.id ])
      expect(result.fetch("REDIS_URL")).to include(runtime.id.to_s)
      expect(agent_run.service_declaration_snapshot.fetch("declarations").sole.fetch("name")).to eq(source.name)
    end

    # @spec CONTAINER-RUNTIME-058
    it "provisions a runtime when another configured service uses its former display name" do
      source = create(:service_container, :redis, :running, account: project.account, name: "redis")
      configured = create(:service_container, :redis, account: project.account, name: "redis [remote]")
      project.service_containers << source
      agent_run.update!(container_host: "remote")
      backend = instance_double(Containers::Backends::RemoteDocker, identifier: "remote")
      allow(Containers).to receive(:backend_for).with("remote").and_return(backend)
      allow(provisioner).to receive(:ensure_running!)

      environment = provisioner.provision(agent_run)

      runtime = ServiceContainer.find(agent_run.reload.service_container_ids.sole)
      expect(runtime).to have_attributes(source_service_container_id: source.id, runtime_host: "remote")
      expect(runtime.name).not_to eq(configured.name)
      expect(configured.reload).to have_attributes(name: "redis [remote]", source_service_container_id: nil)
      expect(environment.fetch("REDIS_URL")).to include(runtime.id.to_s)
      expect(agent_run.service_declaration_snapshot.fetch("declarations").sole.fetch("name")).to eq("redis")
    end

    # @spec CONTAINER-RUNTIME-058
    it "reuses the remote runtime identity after its container has stopped" do
      source = create(:service_container, :redis, :running, account: project.account)
      first = provisioner.send(:service_runtimes_for_host, [ source ], "remote").sole

      second = provisioner.send(:service_runtimes_for_host, [ source ], "remote").sole

      expect(second.id).to eq(first.id)
      expect(second).to have_attributes(container_host: nil, runtime_host: "remote")
      expect(source.host_runtimes.count).to eq(1)
    end

    # @spec CONTAINER-RUNTIME-058
    it "rejects changed runtime configuration without replacing the existing service" do
      source = create(:service_container, :redis, :running, account: project.account)
      runtime = provisioner.send(:service_runtimes_for_host, [ source ], "remote").sole
      source.update!(env: { "REQUIREPASS" => "changed" })

      expect do
        provisioner.send(:service_runtimes_for_host, [ source ], "remote")
      end.to raise_error(described_class::Error, /drain and recreate/)
      expect(runtime.reload.env).to eq({})
      expect(source.reload.status).to eq("running")
    end

    context "when a service container is only linked to a different project" do
      it "does not provision it for this run" do
        # RDR-058: service container access is scoped through the run's own
        # project association, not shared across projects/accounts by default.
        # @spec EXECUTION-ISOLATION-002
        other_project = create(:project)
        other_service_container = create(:service_container, account: other_project.account)
        create(:project_service_container, project: other_project, service_container: other_service_container)

        result = provisioner.provision(agent_run)

        expect(result).to eq({})
        expect(agent_run.reload.service_container_ids).to eq([])
      end
    end

    context "when project has service containers" do
      let(:service_container) do
        create(:service_container,
          image: "postgres:16",
          name: "test-postgres",
          port: 5432,
          env: { "POSTGRES_USER" => "agent", "POSTGRES_PASSWORD" => "agent", "POSTGRES_DB" => "agent_test" })
      end
      let(:service_host) { provisioner.send(:runtime_name, service_container) }

      before do
        create(:project_service_container, project: project, service_container: service_container)
      end

      it "starts stopped containers with per-run database and enqueues metrics collection" do
        stub_postgres_container_start("abc123")

        result = provisioner.provision(agent_run)

        expected_db = provisioner.send(:per_run_db_name, agent_run)
        expect(result).to include("DATABASE_URL")
        expect(result["DATABASE_URL"]).to eq(application_database_url(service_container, service_host, expected_db))
        reloaded_run = agent_run.reload
        expect(reloaded_run.service_container_ids).to eq([ service_container.id ])
        expect_postgres_service_snapshot!(
          agent_run: reloaded_run,
          service_container: service_container,
          service_host: service_host,
          expected_db: expected_db
        )
        expect(ServiceContainerMetricsCollectionJob).to have_been_enqueued.with(service_container.id)
      end

      it "reuses running containers when Docker container is alive" do
        service_container.update!(status: "running", docker_container_id: "alive123")
        alive_container = instance_double(Docker::Container,
          id: "alive123",
          info: {
            "State" => { "Running" => true },
            "NetworkSettings" => {
              "Networks" => { NetworkPolicy::NETWORK_NAME => { "Aliases" => [ service_host ] } }
            }
          },
          json: hardened_container_json(provisioner: provisioner, service_container: service_container))
        allow(Docker::Container).to receive(:get).with("alive123").and_return(alive_container)
        allow(alive_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])
        allow(Docker::Container).to receive(:create).and_call_original

        result = provisioner.provision(agent_run)

        expect(result).to include("DATABASE_URL")
        expect(Docker::Container).not_to have_received(:create)
      end

      it "reuses running legacy containers until cleanup can retire them safely" do
        # @spec CONTAINER-RUNTIME-040
        service_container.update!(status: "running", docker_container_id: "legacy123")
        legacy_container = instance_double(Docker::Container, id: "legacy123", info: {})
        legacy_json = legacy_hardening_json(provisioner: provisioner, service_container: service_container)

        stub_recreated_running_container(
          legacy_container: legacy_container,
          new_container: instance_double(Docker::Container, id: "unused456", info: {}),
          service_host: service_host,
          legacy_json: legacy_json
        )

        result = provisioner.provision(agent_run)

        expect(legacy_container).not_to have_received(:stop)
        expect(legacy_container).not_to have_received(:delete)
        expect(service_container.reload.docker_container_id).to eq("legacy123")
        expect(result).to include("DATABASE_URL")
      end

      it "does not recreate a legacy container while another run still depends on it" do
        # @spec CONTAINER-RUNTIME-004
        service_container.update!(status: "running", docker_container_id: "legacy123")
        other_issue = create(:issue, project: project)
        create(:agent_run, :running, project: project, issue: other_issue,
          service_container_ids: [ service_container.id ])

        legacy_container = running_docker_container(
          id: "legacy123",
          networks: { NetworkPolicy::NETWORK_NAME => { "Aliases" => [ service_host ] } },
          json: legacy_hardening_json(provisioner: provisioner, service_container: service_container)
        )
        allow(Docker::Container).to receive(:get).with("legacy123").and_return(legacy_container)
        allow(legacy_container).to receive_messages(exec: [ [ "(0 rows)" ], [], 0 ], stop: nil, delete: nil)
        allow(Docker::Container).to receive(:create).and_call_original

        result = provisioner.provision(agent_run)

        expect(legacy_container).not_to have_received(:stop)
        expect(legacy_container).not_to have_received(:delete)
        expect(Docker::Container).not_to have_received(:create)
        expect(service_container.reload.docker_container_id).to eq("legacy123")
        expect(result).to include("DATABASE_URL")
      end

      it "connects reused running containers to the requested network with the service alias" do
        service_container.update!(status: "running", docker_container_id: "alive123")
        alive_container = instance_double(Docker::Container,
          id: "alive123",
          info: {
            "State" => { "Running" => true },
            "NetworkSettings" => {
              "Networks" => { NetworkPolicy::NETWORK_NAME => { "Aliases" => [ service_host ] } }
            }
          },
          json: hardened_container_json(provisioner: provisioner, service_container: service_container))
        network = instance_double(Docker::Network, connect: nil, disconnect: nil)

        allow(Docker::Container).to receive(:get).with("alive123").and_return(alive_container)
        allow(Docker::Network).to receive(:get).and_return(network)
        allow(alive_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])

        provisioner.provision(agent_run, network: NetworkPolicy::INFRA_NETWORK_NAME)

        expect(network).to have_received(:connect).with(
          "alive123",
          {},
          "EndpointConfig" => { "Aliases" => [ service_host ] }
        )
      end

      it "keeps shared containers attached to the other active run's Paid network" do
        service_container.update!(status: "running", docker_container_id: "alive123")
        other_issue = create(:issue, project: project)
        create(:agent_run, :running, project: project, issue: other_issue, service_container_ids: [ service_container.id ])
        alive_container = running_docker_container(
          id: "alive123",
          networks: { NetworkPolicy::NETWORK_NAME => { "Aliases" => [ service_host ] } },
          json: hardened_container_json(provisioner: provisioner, service_container: service_container)
        )
        agent_network, infra_network = stub_shared_network_reuse(
          alive_container: alive_container,
          service_host: service_host
        )

        provisioner.provision(agent_run, network: NetworkPolicy::INFRA_NETWORK_NAME)

        expect(infra_network).to have_received(:connect).with(
          "alive123",
          {},
          "EndpointConfig" => { "Aliases" => [ service_host ] }
        )
        expect(agent_network).not_to have_received(:disconnect)
      end

      it "reconnects reused containers when the requested network is missing the service alias" do
        service_container.update!(status: "running", docker_container_id: "alive123")
        alive_container = instance_double(Docker::Container,
          id: "alive123",
          info: {
            "State" => { "Running" => true },
            "NetworkSettings" => { "Networks" => { NetworkPolicy::NETWORK_NAME => { "Aliases" => [] } } }
          },
          json: hardened_container_json(provisioner: provisioner, service_container: service_container))
        network = instance_double(Docker::Network)

        allow(Docker::Container).to receive(:get).with("alive123").and_return(alive_container)
        allow(Docker::Network).to receive(:get).with(NetworkPolicy::NETWORK_NAME).and_return(network)
        allow(network).to receive_messages(disconnect: nil, connect: nil)
        allow(alive_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])

        provisioner.provision(agent_run)

        expect(network).to have_received(:disconnect).with("alive123")
        expect(network).to have_received(:connect).with(
          "alive123",
          {},
          "EndpointConfig" => { "Aliases" => [ service_host ] }
        )
      end

      it "re-provisions when Docker container is dead" do
        service_container.update!(status: "running", docker_container_id: "dead123")
        allow(Docker::Container).to receive(:get).with("dead123")
          .and_raise(Docker::Error::NotFoundError)

        new_container = instance_double(Docker::Container, id: "new456", info: {})
        allow(Docker::Image).to receive(:create)
        allow(Docker::Container).to receive(:create).and_return(new_container)
        allow(new_container).to receive(:start)
        allow(provisioner).to receive(:docker_healthcheck_status).and_return(nil)
        allow(Containers::TcpHealthProbe).to receive(:open?).and_return(true)

        # Stub per-run database creation
        allow(Docker::Container).to receive(:get).with("new456").and_return(new_container)
        allow(new_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])

        result = provisioner.provision(agent_run)

        expect(result).to include("DATABASE_URL")
        expect(service_container.reload.docker_container_id).to eq("new456")
      end
    end

    context "when container start fails" do
      let(:service_container) do
        create(:service_container,
          image: "postgres:16",
          name: "fail-postgres",
          port: 5432,
          env: { "POSTGRES_USER" => "agent", "POSTGRES_PASSWORD" => "agent", "POSTGRES_DB" => "agent_test" })
      end

      before do
        create(:project_service_container, project: project, service_container: service_container)
      end

      it "cleans up the Docker container on failure" do
        docker_container = instance_double(Docker::Container, id: "leak123", info: {})
        allow(Docker::Image).to receive(:create)
        allow(Docker::Container).to receive(:create).and_return(docker_container)
        allow(docker_container).to receive(:start)
        allow(Docker::Container).to receive(:get).with("leak123").and_return(docker_container)
        allow(docker_container).to receive(:stop)
        allow(docker_container).to receive(:delete)

        # Simulate health check timeout by raising directly from wait_for_health!
        allow(provisioner).to receive(:wait_for_health!).and_raise(
          Containers::ServiceProvisioner::Error,
          "Health check timeout for fail-postgres:5432"
        )

        expect { provisioner.provision(agent_run) }
          .to raise_error(Containers::ServiceProvisioner::Error, /Failed to start/)

        expect(docker_container).to have_received(:stop).with(timeout: 10)
        expect(docker_container).to have_received(:delete).with(force: true, v: true)
        expect(service_container.reload.status).to eq("error")
        expect(service_container.docker_container_id).to be_nil
      end

      it "still deletes the container when stop raises ClientError during cleanup" do
        docker_container = instance_double(Docker::Container, id: "leak456", info: {})
        allow(Docker::Image).to receive(:create)
        allow(Docker::Container).to receive(:create).and_return(docker_container)
        allow(docker_container).to receive(:start)
        allow(Docker::Container).to receive(:get).with("leak456").and_return(docker_container)
        allow(docker_container).to receive(:stop)
          .and_raise(Docker::Error::ClientError, "container already stopped")
        allow(docker_container).to receive(:delete)

        allow(provisioner).to receive(:wait_for_health!).and_raise(
          Containers::ServiceProvisioner::Error,
          "Health check timeout for fail-postgres:5432"
        )

        expect { provisioner.provision(agent_run) }
          .to raise_error(Containers::ServiceProvisioner::Error, /Failed to start/)

        expect(docker_container).to have_received(:delete).with(force: true, v: true)
      end
    end

    context "when per-run database creation fails" do
      let(:service_container) do
        create(:service_container,
          image: "postgres:16",
          name: "db-fail-postgres",
          port: 5432,
          status: "running",
          docker_container_id: "shared123",
          env: { "POSTGRES_USER" => "agent", "POSTGRES_PASSWORD" => "agent", "POSTGRES_DB" => "agent_test" })
      end

      before do
        create(:project_service_container, project: project, service_container: service_container)
      end

      it "leaves the shared container record intact" do
        service_host = provisioner.send(:runtime_name, service_container)
        docker_container = instance_double(Docker::Container,
          id: "shared123",
          info: {
            "State" => { "Running" => true },
            "NetworkSettings" => {
              "Networks" => { NetworkPolicy::NETWORK_NAME => { "Aliases" => [ service_host ] } }
            }
          },
          json: hardened_container_json(provisioner: provisioner, service_container: service_container))
        allow(Docker::Container).to receive(:get).with("shared123").and_return(docker_container)
        allow(docker_container).to receive(:exec)
          .and_return([ [], [ "psql: connection refused" ], 2 ])

        expect { provisioner.provision(agent_run) }
          .to raise_error(Containers::ServiceProvisioner::DatabaseError, /Failed to provision PostgreSQL application role/)

        expect(service_container.reload.status).to eq("running")
        expect(service_container.docker_container_id).to eq("shared123")
      end
    end

    context "when Docker container name conflicts" do
      let(:service_container) do
        create(:service_container,
          image: "postgres:16",
          name: "conflict-postgres",
          port: 5432,
          env: { "POSTGRES_USER" => "agent", "POSTGRES_PASSWORD" => "agent", "POSTGRES_DB" => "agent_test" })
      end
      let(:managed_labels) do
        { "paid.service_container" => "true", "paid.service_container_id" => service_container.id.to_s }
      end
      let(:service_host) { provisioner.send(:runtime_name, service_container) }
      let(:stale_json) do
        { "Config" => { "Labels" => managed_labels }, "State" => { "Running" => false } }
      end
      let(:running_json) do
        hardened_container_json(provisioner: provisioner, service_container: service_container)
      end
      let(:running_container) do
        instance_double(Docker::Container,
          id: "running789",
          info: {
            "State" => { "Running" => true },
            "NetworkSettings" => {
              "Networks" => { NetworkPolicy::NETWORK_NAME => { "Aliases" => [ service_host ] } }
            }
          },
          json: running_json)
      end

      before do
        create(:project_service_container, project: project, service_container: service_container)
      end

      def stub_stale_container_retry(service_host, stale_json, new_container, provisioner)
        stale = instance_double(Docker::Container, id: "stale789", info: {})
        allow(Docker::Image).to receive(:create)

        call_count = 0
        allow(Docker::Container).to receive(:create) do
          call_count += 1
          raise Docker::Error::ConflictError, "Conflict. The container name is already in use" if call_count == 1

          new_container
        end

        allow(Docker::Container).to receive(:get).with(service_host).and_return(stale)
        allow(stale).to receive(:json).and_return(stale_json)
        allow(stale).to receive(:stop)
        allow(stale).to receive(:delete)
        allow(new_container).to receive(:start)
        allow(provisioner).to receive(:docker_healthcheck_status).and_return(nil)
        allow(Containers::TcpHealthProbe).to receive(:open?).and_return(true)
        allow(Docker::Container).to receive(:get).with("new789").and_return(new_container)
        allow(new_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])

        stale
      end

      it "removes stale stopped container and retries" do
        new_container = instance_double(Docker::Container, id: "new789", info: {})
        stale = stub_stale_container_retry(service_host, stale_json, new_container, provisioner)

        result = provisioner.provision(agent_run)

        expect(stale).to have_received(:delete).with(force: true, v: true)
        expect(result).to include("DATABASE_URL")
      end

      it "adopts a running container instead of deleting it" do
        allow(Docker::Image).to receive(:create)
        allow(Docker::Container).to receive(:create)
          .and_raise(Docker::Error::ConflictError, "Conflict. The container name is already in use")
        allow(Docker::Container).to receive(:get).with(service_host).and_return(running_container)
        allow(running_container).to receive_messages(json: running_json, stop: nil, delete: nil)
        allow(provisioner).to receive(:docker_healthcheck_status).and_return(nil)
        allow(Containers::TcpHealthProbe).to receive(:open?).and_return(true)

        # Stub per-run database creation
        allow(Docker::Container).to receive(:get).with("running789").and_return(running_container)
        allow(running_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])

        result = provisioner.provision(agent_run)

        expect(running_container).not_to have_received(:stop)
        expect(running_container).not_to have_received(:delete)
        expect(service_container.reload.docker_container_id).to eq("running789")
        expect(result).to include("DATABASE_URL")
      end

      it "adopts a running conflicting legacy container until cleanup can replace it" do
        legacy_json = legacy_hardening_json(
          provisioner: provisioner,
          service_container: service_container,
          overrides: { "HostConfig" => { "CapDrop" => [], "SecurityOpt" => [] } }
        )
        stub_legacy_conflict_adopt(service_host: service_host, running_container: running_container,
          legacy_json: legacy_json)

        result = provisioner.provision(agent_run)

        expect(running_container).not_to have_received(:stop)
        expect(running_container).not_to have_received(:delete)
        expect(service_container.reload.docker_container_id).to eq("running789")
        expect(result).to include("DATABASE_URL")
      end

      it "does not recreate a legacy conflicting container while another run still depends on it" do
        # @spec CONTAINER-RUNTIME-004
        other_issue = create(:issue, project: project)
        create(:agent_run, :running, project: project, issue: other_issue,
          service_container_ids: [ service_container.id ])

        legacy_json = legacy_hardening_json(
          provisioner: provisioner,
          service_container: service_container,
          overrides: { "HostConfig" => { "CapDrop" => [], "SecurityOpt" => [] } }
        )
        stub_legacy_conflict_adopt(service_host: service_host, running_container: running_container,
          legacy_json: legacy_json)

        result = provisioner.provision(agent_run)

        expect(running_container).not_to have_received(:stop)
        expect(running_container).not_to have_received(:delete)
        expect(service_container.reload.docker_container_id).to eq("running789")
        expect(result).to include("DATABASE_URL")
      end

      it "connects adopted running containers to the requested network with the service alias" do
        network = instance_double(Docker::Network)

        allow(Docker::Image).to receive(:create)
        allow(Docker::Container).to receive(:create)
          .and_raise(Docker::Error::ConflictError, "Conflict. The container name is already in use")
        allow(Docker::Container).to receive(:get).with(service_host).and_return(running_container)
        allow(Docker::Container).to receive(:get).with("running789").and_return(running_container)
        allow(Docker::Network).to receive(:get).with(NetworkPolicy::INFRA_NETWORK_NAME).and_return(network)
        allow(Docker::Network).to receive(:get).with(NetworkPolicy::NETWORK_NAME)
          .and_return(instance_double(Docker::Network, disconnect: nil))
        allow(network).to receive(:connect)
        allow(running_container).to receive_messages(json: running_json, stop: nil, delete: nil)
        allow(provisioner).to receive(:docker_healthcheck_status).and_return(nil)
        allow(Containers::TcpHealthProbe).to receive(:open?).and_return(true)
        allow(running_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])

        provisioner.provision(agent_run, network: NetworkPolicy::INFRA_NETWORK_NAME)

        expect(network).to have_received(:connect).with(
          "running789",
          {},
          "EndpointConfig" => { "Aliases" => [ service_host ] }
        )
      end

      it "raises when stale container is not managed by Paid" do
        stale = instance_double(Docker::Container, id: "foreign789", info: {})

        allow(Docker::Image).to receive(:create)
        allow(Docker::Container).to receive(:create)
          .and_raise(Docker::Error::ConflictError, "Conflict. The container name is already in use")
        allow(Docker::Container).to receive(:get).with(service_host).and_return(stale)
        allow(stale).to receive(:json).and_return({ "Config" => { "Labels" => {} } })

        expect { provisioner.provision(agent_run) }
          .to raise_error(Containers::ServiceProvisioner::Error, /not managed by Paid/)
      end

      it "raises when container belongs to a different service_container" do
        stale = instance_double(Docker::Container, id: "wrong789", info: {})
        wrong_labels = { "paid.service_container" => "true", "paid.service_container_id" => "9999" }

        allow(Docker::Image).to receive(:create)
        allow(Docker::Container).to receive(:create)
          .and_raise(Docker::Error::ConflictError, "Conflict. The container name is already in use")
        allow(Docker::Container).to receive(:get).with(service_host).and_return(stale)
        allow(stale).to receive(:json).and_return({ "Config" => { "Labels" => wrong_labels } })

        expect { provisioner.provision(agent_run) }
          .to raise_error(Containers::ServiceProvisioner::Error, /belongs to service_container 9999/)
      end
    end

    context "with environment variable generation" do
      let(:docker_container) do
        instance_double(Docker::Container, id: "test123", info: {}).tap do |c|
          allow(c).to receive(:start)
          allow(c).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])
        end
      end

      before do
        allow(Docker::Image).to receive(:create)
        allow(Docker::Container).to receive(:create).and_return(docker_container)
        allow(Docker::Container).to receive(:get).with("test123").and_return(docker_container)
        allow(provisioner).to receive(:docker_healthcheck_status).and_return(nil)
        allow(Containers::TcpHealthProbe).to receive(:open?).and_return(true)
      end

      # @spec CONTAINER-RUNTIME-052 POSTGRESQL-PERSISTENCE-006
      it "injects a separate application role and makes it own the run database" do
        sc = create(:service_container, image: "postgres:16", name: "pg-runtime", port: 5432,
          env: { "POSTGRES_USER" => "bootstrap", "POSTGRES_PASSWORD" => "bootstrap-password" })
        create(:project_service_container, project:, service_container: sc)

        url = URI.parse(provisioner.provision(agent_run).fetch("DATABASE_URL"))
        database = provisioner.send(:per_run_db_name, agent_run)

        expect(url.user).to match(/\Apaid_app_[0-9a-f]{24}\z/)
        expect(url.password).to match(/\A[0-9a-f]{64}\z/)
        expect(url.password).not_to eq("bootstrap-password")
        expect(docker_container).to have_received(:exec).with(include(
          a_string_including("NOSUPERUSER NOBYPASSRLS CREATEDB CREATEROLE")
        ))
        expect(docker_container).to have_received(:exec).with(include(
          "CREATE DATABASE \"#{database}\" OWNER \"#{url.user}\""
        ))
      end

      # @spec CONTAINER-RUNTIME-052
      it "fails closed without persisting a bootstrap URL when role setup fails" do
        sc = create(:service_container, image: "postgres:16", name: "pg-runtime", port: 5432)
        create(:project_service_container, project:, service_container: sc)
        allow(docker_container).to receive(:exec).with(include(a_string_including("ALTER ROLE")))
          .and_return([ [], [ "SQL containing a secret" ], 1 ])

        expect { provisioner.provision(agent_run) }.to raise_error(
          described_class::DatabaseError, "Failed to provision PostgreSQL application role (exit 1)"
        )
        expect(agent_run.reload.service_environment).to be_blank
      end

      it "generates per-run DATABASE_URL for postgres images" do
        sc = create(:service_container, image: "postgres:16", name: "pg", port: 5432,
          env: { "POSTGRES_USER" => "u", "POSTGRES_PASSWORD" => "p", "POSTGRES_DB" => "d" })
        create(:project_service_container, project: project, service_container: sc)

        result = provisioner.provision(agent_run)
        expected_db = provisioner.send(:per_run_db_name, agent_run)
        expect(result["DATABASE_URL"]).to eq(
          application_database_url(sc, provisioner.send(:runtime_name, sc), expected_db)
        )
      end

      it "injects default postgres env and healthcheck when env is empty" do
        sc = create(:service_container, image: "postgres:16", name: "pg-defaults", port: 5432, env: {})
        create(:project_service_container, project: project, service_container: sc)

        provisioner.provision(agent_run)

        expect(Docker::Container).to have_received(:create).with(
          hash_including(
            "Env" => include(
              "POSTGRES_USER=agent",
              "POSTGRES_PASSWORD=agent",
              "POSTGRES_DB=agent_test"
            ),
            "Healthcheck" => hash_including(
              "Test" => [ "CMD", "pg_isready", "-U", "agent", "-d", "agent_test" ]
            )
          )
        )
      end

      it "treats blank postgres env values as missing and uses per-run database" do
        sc = create(:service_container, image: "postgres:16", name: "pg-blank", port: 5432,
          env: { "POSTGRES_USER" => "", "POSTGRES_PASSWORD" => "  ", "POSTGRES_DB" => nil })
        create(:project_service_container, project: project, service_container: sc)

        result = provisioner.provision(agent_run)

        expect(Docker::Container).to have_received(:create).with(
          hash_including(
            "Env" => include(
              "POSTGRES_USER=agent",
              "POSTGRES_PASSWORD=agent",
              "POSTGRES_DB=agent_test"
            )
          )
        )
        expected_db = provisioner.send(:per_run_db_name, agent_run)
        expect(result["DATABASE_URL"]).to eq(
          application_database_url(sc, provisioner.send(:runtime_name, sc), expected_db)
        )
      end

      it "generates REDIS_URL for redis images" do
        sc = create(:service_container, :redis, name: "redis-test", port: 6379)
        create(:project_service_container, project: project, service_container: sc)

        result = provisioner.provision(agent_run)
        expect(result["REDIS_URL"]).to eq("redis://#{provisioner.send(:runtime_name, sc)}:6379")
      end

      it "omits Healthcheck key for non-postgres containers" do
        sc = create(:service_container, :redis, name: "redis-nohc", port: 6379)
        create(:project_service_container, project: project, service_container: sc)

        provisioner.provision(agent_run)

        expect(Docker::Container).to have_received(:create).with(
          hash_not_including("Healthcheck")
        )
      end

      it "generates SELENIUM_URL for selenium images" do
        sc = create(:service_container, :selenium, name: "selenium-test", port: 4444)
        create(:project_service_container, project: project, service_container: sc)

        result = provisioner.provision(agent_run)
        expect(result["SELENIUM_URL"]).to eq("http://#{provisioner.send(:runtime_name, sc)}:4444")
      end

      it "generates generic vars for unknown images" do
        admin = create(:user, :admin, account: project.account)
        create(:user_setting, user: admin, allowed_service_images: [ "custom:1.0" ])
        sc = create(:service_container, account: project.account, image: "custom:1.0", name: "my-svc", port: 8080)
        create(:project_service_container, project: project, service_container: sc)

        result = provisioner.provision(agent_run)
        expect(result["SERVICE_MY_SVC_HOST"]).to eq(provisioner.send(:runtime_name, sc))
        expect(result["SERVICE_MY_SVC_PORT"]).to eq("8080")
      end
    end
  end

  # @spec CONTAINER-RUNTIME-032
  describe "#service_declarations" do
    let(:project) { create(:project) }
    let(:issue) { create(:issue, project: project) }
    let(:agent_run) { create(:agent_run, project: project, issue: issue) }

    it "returns an empty array when no services are provisioned" do
      expect(provisioner.service_declarations(agent_run)).to eq([])
    end

    it "reconstructs a ServiceDeclaration per provisioned service container without touching Docker" do
      sc = create(:service_container, image: "postgres:16", name: "pg", port: 5432,
        env: { "POSTGRES_USER" => "u", "POSTGRES_PASSWORD" => "p", "POSTGRES_DB" => "d" })
      agent_run.update!(service_container_ids: [ sc.id ])

      declarations = provisioner.service_declarations(agent_run)

      expect(declarations.size).to eq(1)
      declaration = declarations.first
      expect(declaration).to be_a(ExecutionRunners::ServiceDeclaration)
      expect(declaration.name).to eq("pg")
      expect(declaration.image).to eq("postgres:16")
      expect(declaration.port).to eq(5432)
      expect(declaration.type).to eq(:database)
      expected_db = provisioner.send(:per_run_db_name, agent_run)
      expect(declaration.env["DATABASE_URL"]).to eq(
        application_database_url(sc, provisioner.send(:runtime_name, sc), expected_db)
      )
    end

    it "types cache and browser services from the image pattern" do
      redis = create(:service_container, :redis, name: "redis-svc", port: 6379)
      agent_run.update!(service_container_ids: [ redis.id ])

      declaration = provisioner.service_declarations(agent_run).first

      expect(declaration.type).to eq(:cache)
      expect(declaration.env["REDIS_URL"]).to eq("redis://#{provisioner.send(:runtime_name, redis)}:6379")
    end

    it "prefers the persisted run snapshot over mutable ServiceContainer rows" do
      sc = create(:service_container, image: "postgres:16", name: "pg", port: 5432,
        env: { "POSTGRES_USER" => "u", "POSTGRES_PASSWORD" => "p", "POSTGRES_DB" => "d" })
      agent_run.update!(service_container_ids: [ sc.id ])
      original = ExecutionRunners::ServiceDeclaration.new(
        name: "pg",
        image: "postgres:16",
        port: 5432,
        env: { "DATABASE_URL" => "postgres://u:p@paid-svc-a#{sc.account_id}-s#{sc.id}-pg:5432/original_db" },
        type: :database
      )
      agent_run.record_service_declarations!([ original ], container_ids: [ sc.id ])

      sc.update_columns(image: "postgres:17", name: "renamed-pg", port: 6432)

      declaration = provisioner.service_declarations(agent_run).first

      expect(declaration.name).to eq("pg")
      expect(declaration.image).to eq("postgres:16")
      expect(declaration.port).to eq(5432)
      expect(declaration.env["DATABASE_URL"]).to end_with("/original_db")
      expect(declaration.type).to eq(:database)
    end
  end

  describe "resource limits" do
    it "applies postgres resource limits to postgres images" do
      limits = provisioner.send(:resource_limits_for, "postgres:16")
      expect(limits[:memory]).to eq(2 * 1024 * 1024 * 1024)
      expect(limits[:cpu_quota]).to eq(100_000)
      expect(limits[:pids_limit]).to eq(200)
    end

    it "applies redis resource limits to redis images" do
      limits = provisioner.send(:resource_limits_for, "redis:7")
      expect(limits[:memory]).to eq(1 * 1024 * 1024 * 1024)
      expect(limits[:cpu_quota]).to eq(100_000)
      expect(limits[:pids_limit]).to eq(100)
    end

    it "applies selenium resource limits to selenium images" do
      limits = provisioner.send(:resource_limits_for, "selenium/standalone-chrome:latest")
      expect(limits[:memory]).to eq(2 * 1024 * 1024 * 1024)
      expect(limits[:cpu_quota]).to eq(200_000)
      expect(limits[:pids_limit]).to eq(300)
    end

    it "applies default resource limits to unknown images" do
      limits = provisioner.send(:resource_limits_for, "custom:1.0")
      expect(limits[:memory]).to eq(1 * 1024 * 1024 * 1024)
      expect(limits[:cpu_quota]).to eq(100_000)
      expect(limits[:pids_limit]).to eq(200)
    end
  end

  describe "Docker container creation with resource limits" do
    let(:project) { create(:project) }
    let(:issue) { create(:issue, project: project) }
    let(:agent_run) { create(:agent_run, project: project, issue: issue) }
    let(:service_container) do
      create(:service_container,
        image: "postgres:16",
        name: "limits-postgres",
        port: 5432,
        env: { "POSTGRES_USER" => "agent", "POSTGRES_PASSWORD" => "agent", "POSTGRES_DB" => "agent_test" })
    end

    before do
      create(:project_service_container, project: project, service_container: service_container)
      allow(Containers::Provision).to receive(:ensure_network!)
    end

    it "passes resource limits to Docker::Container.create" do
      docker_container = instance_double(Docker::Container, id: "abc123", info: {})
      allow(Docker::Image).to receive(:create)
      allow(Docker::Container).to receive(:create).and_return(docker_container)
      allow(docker_container).to receive_messages(
        start: nil, exec: [ [ "(0 rows)" ], [], 0 ], json: { "State" => { "Health" => { "Status" => "healthy" } } }
      )
      allow(Docker::Container).to receive(:get).with("abc123").and_return(docker_container)
      provisioner.provision(agent_run)

      expected_limits = {
        "Memory" => 2 * 1024 * 1024 * 1024, "MemorySwap" => 2 * 1024 * 1024 * 1024,
        "CpuPeriod" => 100_000, "CpuQuota" => 100_000, "PidsLimit" => 200
      }
      expect(Docker::Container).to have_received(:create)
        .with(hash_including("HostConfig" => hash_including(expected_limits)))
    end

    it "uses a tenant-specific Docker name and network alias" do
      service_host = provisioner.send(:runtime_name, service_container)

      allow(Docker::Image).to receive(:create)
      stub_healthy_created_container("abc123")

      provisioner.provision(agent_run)

      expect(Docker::Container).to have_received(:create).with(
        hash_including(
          "name" => service_host,
          "NetworkingConfig" => {
            "EndpointsConfig" => {
              NetworkPolicy::NETWORK_NAME => { "Aliases" => [ service_host ] }
            }
          }
        )
      )
    end

    it "creates the container with baseline security hardening" do
      # @spec CONTAINER-RUNTIME-040
      allow(Docker::Image).to receive(:create)
      stub_healthy_created_container("abc123")

      provisioner.provision(agent_run)

      expect(Docker::Container).to have_received(:create).with(
        hash_including(
          "User" => "postgres",
          "HostConfig" => hash_including(
            "ReadonlyRootfs" => true,
            "CapDrop" => [ "ALL" ],
            "SecurityOpt" => [ "no-new-privileges:true" ]
          )
        )
      )
    end

    it "applies the postgres tmpfs and capability profile for postgres images" do
      # @spec CONTAINER-RUNTIME-040
      allow(Docker::Image).to receive(:create)
      stub_healthy_created_container("abc123")

      provisioner.provision(agent_run)

      expect(Docker::Container).to have_received(:create).with(
        hash_including(
          "User" => "postgres",
          "HostConfig" => hash_including(
            "CapAdd" => [ "CHOWN", "DAC_OVERRIDE", "FOWNER", "SETGID", "SETUID" ],
            "Tmpfs" => hash_including(
              "/var/lib/postgresql/data" => a_string_matching(/mode=0700/).and(a_string_matching(/uid=999/)).and(a_string_matching(/gid=999/)),
              "/var/run/postgresql" => a_string_matching(/mode=3775/).and(a_string_matching(/uid=999/)).and(a_string_matching(/gid=999/))
            )
          )
        )
      )
    end

    it "rejects hardening capability overrides that would weaken a built-in profile" do
      # @spec CONTAINER-RUNTIME-040
      service_container.update!(env: {
        "POSTGRES_USER" => "agent",
        "POSTGRES_PASSWORD" => "agent",
        "POSTGRES_DB" => "agent_test",
        "PAID_SERVICE_HARDENING" => {
          "cap_add" => [ "NET_BIND_SERVICE" ]
        }
      })
      allow(Docker::Image).to receive(:create)

      expect { provisioner.provision(agent_run) }
        .to raise_error(
          Containers::ServiceProvisioner::Error,
          /PAID_SERVICE_HARDENING\.cap_add cannot add capabilities beyond the built-in postgres profile: NET_BIND_SERVICE/
        )
    end

    it "rejects built-in profile overrides that restore a writable root filesystem" do
      # @spec CONTAINER-RUNTIME-040
      service_container.update!(env: {
        "POSTGRES_USER" => "agent",
        "POSTGRES_PASSWORD" => "agent",
        "POSTGRES_DB" => "agent_test",
        "PAID_SERVICE_HARDENING" => {
          "readonly_rootfs" => false
        }
      })
      allow(Docker::Image).to receive(:create)

      expect { provisioner.provision(agent_run) }
        .to raise_error(
          Containers::ServiceProvisioner::Error,
          /PAID_SERVICE_HARDENING\.readonly_rootfs cannot disable the built-in postgres profile/
        )
    end

    it "rejects built-in profile overrides that switch the runtime user back to root" do
      # @spec CONTAINER-RUNTIME-040
      service_container.update!(env: {
        "POSTGRES_USER" => "agent",
        "POSTGRES_PASSWORD" => "agent",
        "POSTGRES_DB" => "agent_test",
        "PAID_SERVICE_HARDENING" => {
          "user" => "root"
        }
      })
      allow(Docker::Image).to receive(:create)

      expect { provisioner.provision(agent_run) }
        .to raise_error(
          Containers::ServiceProvisioner::Error,
          /PAID_SERVICE_HARDENING\.user cannot override the built-in postgres runtime user/
        )
    end

    it "pins known service families to non-root runtime users" do
      # @spec CONTAINER-RUNTIME-040
      expect(provisioner.send(:built_in_hardening_profile_for, "postgres:16")[:user]).to eq("postgres")
      expect(provisioner.send(:built_in_hardening_profile_for, "redis:7-alpine")[:user]).to eq("redis")
      expect(provisioner.send(:built_in_hardening_profile_for, "selenium/standalone-chromium:latest")[:user]).to eq("seluser")
    end

    it "does not treat substring matches as built-in hardening families" do
      # @spec CONTAINER-RUNTIME-040
      profile = provisioner.send(:built_in_hardening_profile_for, "ghcr.io/acme/custom-postgres:1.0")

      expect(profile).to eq(Containers::ServiceProvisioner::DEFAULT_HARDENING_PROFILE)
    end

    context "with an unrecognized image" do
      let(:custom_account) { create(:account) }
      let(:project) { create(:project, account: custom_account) }
      let(:issue) { create(:issue, project: project) }
      let(:agent_run) { create(:agent_run, project: project, issue: issue) }
      let(:service_container) do
        admin = create(:user, account: custom_account)
        admin.add_role(:admin, custom_account)
        create(:user_setting, user: admin, allowed_service_images: [ "custom-service:1.0" ])

        create(:service_container,
          account: custom_account,
          image: "custom-service:1.0",
          name: "limits-custom",
          port: 9000,
          env: {})
      end

      it "keeps the root filesystem writable by default for compatibility" do
        # @spec CONTAINER-RUNTIME-040
        allow(Docker::Image).to receive(:create)
        stub_healthy_created_container("abc123")

        provisioner.provision(agent_run)

        expect(Docker::Container).to have_received(:create).with(
          hash_including(
            "HostConfig" => hash_including(
              "ReadonlyRootfs" => false,
              "CapDrop" => [ "ALL" ],
              "CapAdd" => [],
              "SecurityOpt" => [ "no-new-privileges:true" ],
              "Tmpfs" => {}
            )
          )
        )
        expect(Docker::Container).to have_received(:create).with(satisfy { |config| !config.key?("User") })
      end

      it "accepts a reserved hardening override profile from env JSON" do
        # @spec CONTAINER-RUNTIME-040
        service_container.update!(env: custom_hardening_env)
        allow(Docker::Image).to receive(:create)
        stub_healthy_created_container("abc123")

        provisioner.provision(agent_run)

        expect(Docker::Container).to have_received(:create).with(
          hash_including(
            "Env" => [ "APP_MODE=test" ],
            "User" => "1000:1000",
            "HostConfig" => hash_including(
              "ReadonlyRootfs" => true,
              "CapAdd" => [ "NET_BIND_SERVICE" ],
              "Tmpfs" => {
                "/var/lib/custom" => "size=65536,mode=0750,uid=1000,gid=1000"
              }
            )
          )
        )
      end

      it "rejects unsupported hardening capability overrides" do
        # @spec CONTAINER-RUNTIME-040
        service_container.update!(env: {
          "PAID_SERVICE_HARDENING" => {
            "cap_add" => [ "SYS_ADMIN" ]
          }
        })
        allow(Docker::Image).to receive(:create)

      expect { provisioner.provision(agent_run) }
        .to raise_error(
          Containers::ServiceProvisioner::Error,
          /PAID_SERVICE_HARDENING\.cap_add contains unsupported capabilities: SYS_ADMIN/
        )
    end
  end
  end

  describe "Docker HEALTHCHECK-aware health monitoring" do
    it "returns true when Docker HEALTHCHECK reports healthy" do
      sc = create(:service_container, status: "running", docker_container_id: "healthy123")
      container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get).with("healthy123").and_return(container)
      allow(container).to receive(:json).and_return({
        "State" => { "Running" => true, "Health" => { "Status" => "healthy" } }
      })

      result = provisioner.send(:docker_healthcheck_status, sc)
      expect(result).to be true
    end

    it "returns false when Docker HEALTHCHECK reports unhealthy" do
      sc = create(:service_container, status: "running", docker_container_id: "unhealthy123")
      container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get).with("unhealthy123").and_return(container)
      allow(container).to receive(:json).and_return({
        "State" => { "Running" => true, "Health" => { "Status" => "unhealthy" } }
      })

      result = provisioner.send(:docker_healthcheck_status, sc)
      expect(result).to be false
    end

    it "returns nil when no HEALTHCHECK is configured" do
      sc = create(:service_container, status: "running", docker_container_id: "nohc123")
      container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get).with("nohc123").and_return(container)
      allow(container).to receive(:json).and_return({
        "State" => { "Running" => true }
      })

      result = provisioner.send(:docker_healthcheck_status, sc)
      expect(result).to be_nil
    end

    it "returns nil when docker_container_id is blank" do
      sc = create(:service_container, status: "stopped", docker_container_id: nil)

      result = provisioner.send(:docker_healthcheck_status, sc)
      expect(result).to be_nil
    end

    it "probes from inside the container when the backend is remote and no healthcheck exists" do
      sc = create(:service_container, status: "running", docker_container_id: "remote123", name: "redis", port: 6379)
      container = instance_double(Docker::Container)
      backend = Containers::Backends::LocalDocker.new

      allow(backend).to receive(:remote?).and_return(true)
      allow(Containers).to receive(:backend).and_return(backend)
      allow(Docker::Container).to receive(:get).with("remote123").and_return(container)
      allow(Containers::TcpHealthProbe).to receive(:open?).and_return(true)

      expect(provisioner.send(:tcp_port_open?, sc)).to be(true)
      expect(Containers::TcpHealthProbe).to have_received(:open?).with(
        backend: backend,
        container: container,
        fallback_on_missing_tools: false,
        host: a_string_matching(/\Apaid-svc-/),
        port: 6379
      )
    end
  end

  describe "metrics collection scheduling" do
    let(:project) { create(:project) }
    let(:issue) { create(:issue, project: project) }
    let(:agent_run) { create(:agent_run, project: project, issue: issue) }
    let(:service_container) do
      create(:service_container,
        image: "postgres:16",
        name: "metrics-postgres",
        port: 5432,
        env: { "POSTGRES_USER" => "agent", "POSTGRES_PASSWORD" => "agent", "POSTGRES_DB" => "agent_test" })
    end

    before do
      create(:project_service_container, project: project, service_container: service_container)
      allow(Containers::Provision).to receive(:ensure_network!)
      allow(Docker::Image).to receive(:create)
      docker_container = instance_double(Docker::Container, id: "m123", info: {})
      allow(docker_container).to receive(:start)
      allow(docker_container).to receive(:exec).and_return([ [ "(0 rows)" ], [], 0 ])
      allow(Docker::Container).to receive(:create).and_return(docker_container)
      allow(Docker::Container).to receive(:get).with("m123").and_return(docker_container)
      allow(provisioner).to receive(:docker_healthcheck_status).and_return(nil)
      allow(Containers::TcpHealthProbe).to receive(:open?).and_return(true)
    end

    it "silently handles concurrency errors from duplicate metrics job enqueues" do
      allow(ServiceContainerMetricsCollectionJob).to receive(:perform_later)
        .and_raise(GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError)
      allow(Rails.logger).to receive(:info).and_call_original

      expect { provisioner.provision(agent_run) }.not_to raise_error
      expect(Rails.logger).to have_received(:info).with(
        hash_including(message: "service_provisioner.metrics_job_already_enqueued",
                       service_container_id: service_container.id)
      )
    end
  end

  describe "#cleanup" do
    let(:project) { create(:project) }
    let(:issue) { create(:issue, project: project) }
    let(:service_container) { create(:service_container, :running) }

    before do
      create(:project_service_container, project: project, service_container: service_container)
    end

    # @spec CONTAINER-RUNTIME-004 PARTIAL-CLOSEOUT-032
    it "releases services while the owning validation run is still running" do
      agent_run = create(:agent_run, :running, project:, issue:,
        service_container_ids: [ service_container.id ])
      docker_container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive_messages(exec: [ [], [], 0 ], stop: nil, delete: nil)

      provisioner.cleanup(agent_run)

      expect(service_container.reload.status).to eq("stopped")
      expect(agent_run.reload.service_container_ids).to eq([])
    end

    # @spec CONTAINER-RUNTIME-004 PARTIAL-CLOSEOUT-032
    it "cleans a deleted run's owned resources without updating its row" do
      agent_run = create(:agent_run, :completed, project:, issue:,
        service_container_ids: [ service_container.id ])
      docker_container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive_messages(exec: [ [], [], 0 ], stop: nil, delete: nil)
      agent_run.delete

      expect { provisioner.cleanup(agent_run, persist: false) }.not_to raise_error

      expect(service_container.reload.status).to eq("stopped")
      expect(docker_container).to have_received(:delete).with(force: true, v: true)
    end

    it "drops per-run database and stops containers with no active runs" do
      agent_run = create(:agent_run, :completed, project: project, issue: issue,
        service_container_ids: [ service_container.id ])

      docker_container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec).and_return([ [], [], 0 ])
      allow(docker_container).to receive(:stop)
      allow(docker_container).to receive(:delete)

      provisioner.cleanup(agent_run)

      expect(docker_container).to have_received(:exec).at_least(:once)
      expect(docker_container).to have_received(:delete).with(force: true, v: true)
      expect(service_container.reload.status).to eq("stopped")
      expect(agent_run.reload.service_container_ids).to eq([])
    end

    it "does not persist other dirty attributes while clearing service containers" do
      agent_run = create(:agent_run, :completed, project: project, issue: issue,
        service_container_ids: [ service_container.id ],
        service_environment: nil)
      old_environment = { "DATABASE_URL" => "postgres://agent:agent@pg:5432/old_attempt" }
      docker_container = instance_double(Docker::Container)

      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec).and_return([ [], [], 0 ])
      allow(docker_container).to receive(:stop)
      allow(docker_container).to receive(:delete)

      agent_run.service_environment = old_environment
      provisioner.cleanup(agent_run)

      expect(agent_run.reload.service_environment).to be_nil
      expect(agent_run.service_container_ids).to eq([])
    end

    it "leaves containers running when other runs still need them" do
      agent_run = create(:agent_run, :completed, project: project, issue: issue,
        service_container_ids: [ service_container.id ])
      create(:agent_run, :running, project: project, issue: issue,
        service_container_ids: [ service_container.id ])

      docker_container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec).and_return([ [], [], 0 ])

      provisioner.cleanup(agent_run)

      expect(service_container.reload.status).to eq("running")
    end

    it "does not drop the shared per-run database while an overlapping preview on the same agent run is still active" do
      agent_run = create(:agent_run, :completed, project: project, issue: issue,
        service_container_ids: [ service_container.id ])
      PreviewProvisionState.create!(agent_run: agent_run, active_count: 1)

      docker_container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec)
      allow(docker_container).to receive(:stop)
      allow(docker_container).to receive(:delete)

      provisioner.cleanup(agent_run)

      expect(docker_container).not_to have_received(:exec)
      expect(docker_container).to have_received(:delete).with(force: true, v: true)
      expect(service_container.reload.status).to eq("stopped")
    end

    it "handles empty service_container_ids gracefully" do
      agent_run = create(:agent_run, project: project, issue: issue,
        service_container_ids: [])

      expect { provisioner.cleanup(agent_run) }.not_to raise_error
    end

    it "still deletes the container when stop raises ClientError" do
      agent_run = create(:agent_run, :completed, project: project, issue: issue,
        service_container_ids: [ service_container.id ])

      docker_container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec).and_return([ [], [], 0 ])
      allow(docker_container).to receive(:stop)
        .and_raise(Docker::Error::ClientError, "container already stopped")
      allow(docker_container).to receive(:delete)

      provisioner.cleanup(agent_run)

      expect(docker_container).to have_received(:delete).with(force: true, v: true)
      expect(service_container.reload.status).to eq("stopped")
    end

    it "continues cleanup even if database drop fails" do
      agent_run = create(:agent_run, :completed, project: project, issue: issue,
        service_container_ids: [ service_container.id ])

      docker_container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec)
        .and_raise(Docker::Error::DockerError, "connection refused")
      allow(docker_container).to receive(:stop)
      allow(docker_container).to receive(:delete)

      expect { provisioner.cleanup(agent_run) }.not_to raise_error
      expect(service_container.reload.status).to eq("stopped")
    end

    it "retires a legacy-hardened container during cleanup after the run releases it" do
      legacy_json = legacy_hardening_json(provisioner: provisioner, service_container: service_container)
      docker_container = instance_double(Docker::Container, json: legacy_json)
      agent_run = create(:agent_run, :completed, project: project, issue: issue,
        service_container_ids: [ service_container.id ])

      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec).and_return([ [], [], 0 ])
      allow(docker_container).to receive(:stop)
      allow(docker_container).to receive(:delete)

      provisioner.cleanup(agent_run)

      expect(docker_container).to have_received(:stop).with(timeout: 10)
      expect(docker_container).to have_received(:delete).with(force: true, v: true)
      expect(service_container.reload.status).to eq("stopped")
    end
  end

  describe "#cleanup_service_containers" do
    let(:project) { create(:project) }
    let(:issue) { create(:issue, project: project) }
    let(:service_container) { create(:service_container, :running) }
    let(:agent_run) { create(:agent_run, :completed, project: project, issue: issue) }

    before do
      create(:project_service_container, project: project, service_container: service_container)
    end

    # @spec CONTAINER-RUNTIME-004 PARTIAL-CLOSEOUT-032
    it "retains the active main run's service during transient preview cleanup" do
      previous_db = provisioner.send(:per_run_db_name, agent_run, stale_requeue_count: 0)
      current_db = provisioner.send(:per_run_db_name, agent_run, stale_requeue_count: 1)
      agent_run.update!(status: "running", service_container_ids: [ service_container.id ],
        service_environment: { "DATABASE_URL" => "postgres://agent:agent@pg:5432/#{current_db}" })
      docker_container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive_messages(exec: [ [], [], 0 ], stop: nil, delete: nil)

      provisioner.cleanup_service_containers([ service_container.id ], agent_run:,
        service_environment: { "DATABASE_URL" => "postgres://agent:agent@pg:5432/#{previous_db}" }, stale_requeue_count: 0)

      expect(service_container.reload.status).to eq("running")
      expect(docker_container).not_to have_received(:delete)
      expect(agent_run.reload.service_container_ids).to eq([ service_container.id ])
    end

    it "drops the per-run database resolved from the supplied environment and stops idle containers" do
      docker_container = instance_double(Docker::Container)
      commands = []
      db_name = provisioner.send(:per_run_db_name, agent_run)

      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec) do |cmd|
        commands << cmd
        [ [], [], 0 ]
      end
      allow(docker_container).to receive(:stop)
      allow(docker_container).to receive(:delete)

      provisioner.cleanup_service_containers(
        [ service_container.id ],
        agent_run: agent_run,
        service_environment: { "DATABASE_URL" => "postgres://agent:agent@pg:5432/#{db_name}" }
      )

      expect(commands.map(&:last)).to include("DROP DATABASE IF EXISTS \"#{db_name}\"")
      expect(docker_container).to have_received(:delete).with(force: true, v: true)
      expect(service_container.reload.status).to eq("stopped")
    end

    it "does not clear the agent run's persisted service container associations" do
      agent_run.update!(service_container_ids: [ service_container.id ])
      docker_container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec).and_return([ [], [], 0 ])
      allow(docker_container).to receive(:stop)
      allow(docker_container).to receive(:delete)

      provisioner.cleanup_service_containers(
        [ service_container.id ],
        agent_run: agent_run,
        service_environment: {}
      )

      expect(agent_run.reload.service_container_ids).to eq([ service_container.id ])
    end

    it "resolves the database name from the supplied environment, not the agent run's" do
      persisted_db = provisioner.send(:per_run_db_name, agent_run, stale_requeue_count: 9)
      captured_db = provisioner.send(:per_run_db_name, agent_run)
      agent_run.update!(service_environment: { "DATABASE_URL" => "postgres://agent:agent@pg:5432/#{persisted_db}" })

      docker_container = instance_double(Docker::Container)
      commands = []
      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec) do |cmd|
        commands << cmd
        [ [], [], 0 ]
      end
      allow(docker_container).to receive_messages(stop: true, delete: true)

      provisioner.cleanup_service_containers(
        [ service_container.id ],
        agent_run: agent_run,
        service_environment: { "DATABASE_URL" => "postgres://agent:agent@pg:5432/#{captured_db}" }
      )

      expect(commands.map(&:last)).to include("DROP DATABASE IF EXISTS \"#{captured_db}\"")
    end

    it "skips dropping the per-run database while an overlapping preview state remains active" do
      PreviewProvisionState.create!(agent_run: agent_run, active_count: 1)
      docker_container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get)
        .with(service_container.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec)
      allow(docker_container).to receive_messages(stop: true, delete: true)

      provisioner.cleanup_service_containers(
        [ service_container.id ],
        agent_run: agent_run,
        service_environment: { "DATABASE_URL" => "postgres://agent:agent@pg:5432/#{provisioner.send(:per_run_db_name, agent_run)}" }
      )

      expect(docker_container).not_to have_received(:exec)
    end

    it "logs and continues cleaning up remaining containers when one raises" do
      failing = create(:service_container, :running)
      create(:project_service_container, project: project, service_container: failing)
      docker = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get).and_return(docker)
      allow(docker).to receive_messages(exec: [ [], [], 0 ], stop: true, delete: true)
      allow(Rails.logger).to receive(:warn)
      allow(provisioner).to receive(:stop_container!) do |sc|
        raise StandardError, "boom" if sc.id == failing.id

        sc.update!(status: "stopped", docker_container_id: nil)
      end

      provisioner.cleanup_service_containers([ service_container.id, failing.id ],
        agent_run: agent_run, service_environment: {})

      expect(Rails.logger).to have_received(:warn)
        .with(hash_including(message: "service_provisioner.cleanup_container_failed", name: failing.name))
      expect(service_container.reload.status).to eq("stopped")
    end
  end

  describe "per-run database isolation" do
    let(:project) { create(:project) }
    let(:issue) { create(:issue, project: project) }
    let(:agent_run) { create(:agent_run, project: project, issue: issue) }

    it "generates unique database names per agent run" do
      db_name = provisioner.send(:per_run_db_name, agent_run)
      expect(db_name).to start_with("agent_run_")
      expect(db_name).not_to include("-")
    end

    it "generates distinct database names for stale requeue attempts" do
      first_attempt = provisioner.send(:per_run_db_name, agent_run)

      agent_run.update!(stale_requeue_count: 1)
      second_attempt = provisioner.send(:per_run_db_name, agent_run)

      expect(first_attempt).to end_with("_attempt_0")
      expect(second_attempt).to end_with("_attempt_1")
      expect(second_attempt).not_to eq(first_attempt)
    end

    it "creates a new database when it does not exist" do
      sc = create(:service_container, :running)
      docker_container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get)
        .with(sc.docker_container_id).and_return(docker_container)

      # First exec: check existence (not found)
      # Second exec: create database
      call_count = 0
      allow(docker_container).to receive(:exec) do |_cmd|
        call_count += 1
        if call_count == 1
          [ [ "(0 rows)" ], [], 0 ]
        else
          [ [ "CREATE DATABASE" ], [], 0 ]
        end
      end

      db_name = provisioner.send(:per_run_db_name, agent_run)
      expect { provisioner.send(:create_per_run_database, sc, db_name) }.not_to raise_error
      role = Containers::PostgresApplicationRole.credentials_for(sc, db_name).fetch(:user)
      expect(docker_container).to have_received(:exec).with(include(
        "CREATE DATABASE \"#{db_name}\" OWNER \"#{role}\""
      ))
    end

    it "quotes database and owner identifiers in create statements" do
      sc = create(:service_container, :running, env: {
        "POSTGRES_USER" => "agent\" WITH SUPERUSER --",
        "POSTGRES_PASSWORD" => "agent",
        "POSTGRES_DB" => "agent_test"
      })
      docker_container = instance_double(Docker::Container)
      commands = []

      allow(Docker::Container).to receive(:get)
        .with(sc.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec) do |cmd|
        commands << cmd
        commands.one? ? [ [ "(0 rows)" ], [], 0 ] : [ [ "CREATE DATABASE" ], [], 0 ]
      end

      db_name = provisioner.send(:per_run_db_name, agent_run)
      provisioner.send(:create_per_run_database, sc, db_name)

      expect(commands.last).to include("-d", "agent_test")
      role = Containers::PostgresApplicationRole.credentials_for(sc, db_name).fetch(:user)
      expect(commands.map(&:last)).to include("CREATE DATABASE \"#{db_name}\" OWNER \"#{role}\"")
      expect(commands).to all(include("-U", "agent\" WITH SUPERUSER --"))
    end

    it "quotes database identifiers in drop statements" do
      sc = create(:service_container, :running)
      docker_container = instance_double(Docker::Container)
      commands = []

      allow(Docker::Container).to receive(:get)
        .with(sc.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec) do |cmd|
        commands << cmd
        [ [], [], 0 ]
      end

      db_name = provisioner.send(:per_run_db_name, agent_run)
      provisioner.send(:drop_per_run_database, sc, db_name)

      expect(commands).to all(include("-d", "agent_test"))
      expect(commands.map(&:last)).to include("DROP DATABASE IF EXISTS \"#{db_name}\"")
    end

    it "drops the database from the stored DATABASE_URL instead of mutable run state" do
      sc = create(:service_container, :running)
      docker_container = instance_double(Docker::Container)
      commands = []
      original_db_name = provisioner.send(:per_run_db_name, agent_run)

      agent_run.update!(
        stale_requeue_count: 1,
        service_environment: { "DATABASE_URL" => "postgres://agent:agent@pg:5432/#{original_db_name}" }
      )

      allow(Docker::Container).to receive(:get)
        .with(sc.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec) do |cmd|
        commands << cmd
        [ [], [], 0 ]
      end
      allow(docker_container).to receive(:stop)
      allow(docker_container).to receive(:delete)

      provisioner.cleanup(agent_run.tap { |run| run.service_container_ids = [ sc.id ] })

      expect(commands.map(&:last)).to include("DROP DATABASE IF EXISTS \"#{original_db_name}\"")
    end

    it "uses the captured stale requeue count when DATABASE_URL is unavailable" do
      sc = create(:service_container, :running)
      docker_container = instance_double(Docker::Container)
      commands = []
      original_db_name = provisioner.send(:per_run_db_name, agent_run, stale_requeue_count: 0)

      agent_run.update!(stale_requeue_count: 1, service_environment: nil)

      allow(Docker::Container).to receive(:get)
        .with(sc.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec) do |cmd|
        commands << cmd
        [ [], [], 0 ]
      end
      allow(docker_container).to receive_messages(stop: true, delete: true)

      provisioner.cleanup(
        agent_run.tap { |run| run.service_container_ids = [ sc.id ] },
        stale_requeue_count: 0
      )

      expect(commands.map(&:last)).to include("DROP DATABASE IF EXISTS \"#{original_db_name}\"")
    end

    it "skips legacy shared database URLs during cleanup" do
      sc = create(:service_container, :running)
      docker_container = instance_double(Docker::Container)

      agent_run.update!(
        service_environment: { "DATABASE_URL" => "postgres://agent:agent@pg:5432/agent_test" }
      )

      allow(Docker::Container).to receive(:get)
        .with(sc.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec)
      allow(docker_container).to receive(:stop)
      allow(docker_container).to receive(:delete)

      provisioner.cleanup(agent_run.tap { |run| run.service_container_ids = [ sc.id ] })

      expect(docker_container).not_to have_received(:exec)
      expect(docker_container).to have_received(:delete).with(force: true, v: true)
    end

    it "skips configured postgres database URLs during cleanup" do
      sc = create(:service_container, :running, env: {
        "POSTGRES_USER" => "agent",
        "POSTGRES_PASSWORD" => "agent",
        "POSTGRES_DB" => "app_test"
      })
      docker_container = instance_double(Docker::Container)

      agent_run.update!(
        service_environment: { "DATABASE_URL" => "postgres://agent:agent@pg:5432/app_test" }
      )

      allow(Docker::Container).to receive(:get)
        .with(sc.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec)
      allow(docker_container).to receive(:stop)
      allow(docker_container).to receive(:delete)

      provisioner.cleanup(agent_run.tap { |run| run.service_container_ids = [ sc.id ] })

      expect(docker_container).not_to have_received(:exec)
      expect(docker_container).to have_received(:delete).with(force: true, v: true)
    end

    it "skips per-run database URLs for a different agent run" do
      sc = create(:service_container, :running)
      docker_container = instance_double(Docker::Container)
      other_run = create(:agent_run, project: project, issue: create(:issue, project: project))
      other_db_name = provisioner.send(:per_run_db_name, other_run)

      agent_run.update!(
        service_environment: { "DATABASE_URL" => "postgres://agent:agent@pg:5432/#{other_db_name}" }
      )

      allow(Docker::Container).to receive(:get)
        .with(sc.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec)
      allow(docker_container).to receive(:stop)
      allow(docker_container).to receive(:delete)

      provisioner.cleanup(agent_run.tap { |run| run.service_container_ids = [ sc.id ] })

      expect(docker_container).not_to have_received(:exec)
      expect(docker_container).to have_received(:delete).with(force: true, v: true)
    end

    it "logs and continues when Docker transport fails during drop" do
      sc = create(:service_container, :running)
      allow(Docker::Container).to receive(:get)
        .with(sc.docker_container_id).and_raise(Excon::Error.new("connection reset"))

      expect(Rails.logger).to receive(:warn).with(
        hash_including(
          message: "service_provisioner.database_drop_error",
          db_name: provisioner.send(:per_run_db_name, agent_run),
          service_container: sc.name,
          error: "connection reset"
        )
      )

      db_name = provisioner.send(:per_run_db_name, agent_run)
      expect { provisioner.send(:drop_per_run_database, sc, db_name) }.not_to raise_error
    end

    it "connects psql commands to the configured postgres database" do
      sc = create(:service_container, :running, env: {
        "POSTGRES_USER" => "agent",
        "POSTGRES_PASSWORD" => "agent",
        "POSTGRES_DB" => "app_test"
      })
      docker_container = instance_double(Docker::Container)
      commands = []

      allow(Docker::Container).to receive(:get)
        .with(sc.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec) do |cmd|
        commands << cmd
        commands.one? ? [ [ "(0 rows)" ], [], 0 ] : [ [ "CREATE DATABASE" ], [], 0 ]
      end

      db_name = provisioner.send(:per_run_db_name, agent_run)
      provisioner.send(:create_per_run_database, sc, db_name)

      expect(commands).to all(include("-d", "app_test"))
    end

    it "skips creation when database already exists (idempotent)" do
      sc = create(:service_container, :running)
      docker_container = instance_double(Docker::Container)
      allow(Docker::Container).to receive(:get)
        .with(sc.docker_container_id).and_return(docker_container)
      allow(docker_container).to receive(:exec)
        .and_return([ [ "(1 row)" ], [], 0 ])

      db_name = provisioner.send(:per_run_db_name, agent_run)
      provisioner.send(:create_per_run_database, sc, db_name)
      expect(docker_container).not_to have_received(:exec).with(include(a_string_starting_with("CREATE DATABASE")))
    end
  end
end
