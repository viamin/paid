# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::Backends::RemoteDocker, :no_db do
  subject(:backend) do
    described_class.new(
      host: "worker-1.internal",
      identifier: "worker-1",
      tls_config: tls_config
    )
  end

  let(:connection) { instance_double(Docker::Connection) }
  let(:container) { instance_double(Docker::Container) }
  let(:network) { instance_double(Docker::Network) }
  let(:volume) { instance_double(Docker::Volume) }
  let(:image) { instance_double(Docker::Image) }

  let(:tls_config) do
    {
      client_cert: "/etc/paid/certs/client-cert.pem",
      client_key: "/etc/paid/certs/client-key.pem",
      ssl_ca_file: "/etc/paid/certs/ca.pem"
    }
  end

  before do
    allow(Docker::Connection).to receive(:new).and_return(connection)
  end

  # @spec CONTAINER-RUNTIME-082
  it_behaves_like "bounded Docker HTTP transport"


  it "reports a remote backend identifier" do
    expect(backend.identifier).to eq("worker-1")
    expect(backend).to be_remote
    expect(backend.supports_host_paths?).to be(false)
  end

  it "creates a tls docker connection for the remote host" do
    backend

    expect(Docker::Connection).to have_received(:new).with(
      "tcp://worker-1.internal:2376",
      hash_including(
        client_cert: tls_config[:client_cert],
        client_key: tls_config[:client_key],
        ssl_ca_file: tls_config[:ssl_ca_file],
        scheme: "https"
      )
    )
  end

  it "delegates ping through the connection" do
    allow(Docker).to receive(:ping).with(connection).and_return("OK")

    expect(backend.ping).to eq("OK")
  end

  it "delegates container operations through the remote connection" do
    allow(Docker::Container).to receive(:create).with({ "Image" => "paid-agent:latest" }, connection).and_return(container)
    allow(Docker::Container).to receive(:get).with("abc123", {}, connection).and_return(container)
    allow(Docker::Container).to receive(:all).with({ all: true }, connection).and_return([ container ])

    expect(backend.create_container("Image" => "paid-agent:latest")).to eq(container)
    expect(backend.get_container("abc123")).to eq(container)
    expect(backend.list_containers(all: true)).to eq([ container ])
  end

  # @spec LLM-ROUTING-013
  it "does not require a mutable connection when stopping without a deadline" do
    allow(container).to receive(:stop)
    expect(container).not_to receive(:connection)

    backend.stop_container(container, timeout: 0)

    expect(container).to have_received(:stop).once
  end

  it "routes upgraded stdin exec through the remote container handle" do
    input = StringIO.new("hello")
    allow(Containers::DockerExecWithStdin).to receive(:call).and_return([ [ "hello" ], [], 0 ])

    result = backend.exec_in_container_with_stdin(container, [ "cat" ], stdin: input, wait: 5)

    expect(result).to eq([ [ "hello" ], [], 0 ])
    expect(Containers::DockerExecWithStdin).to have_received(:call)
      .with(container:, command: [ "cat" ], stdin: input, wait: 5)
  end

  # @spec LLM-ROUTING-013
  it "passes the supplied deadline to the upgraded stdin exec sequence" do
    input = StringIO.new("hello")
    allow(Containers::DockerExecWithStdin).to receive(:call).and_return([ [], [], 0 ])

    backend.exec_in_container_with_stdin(container, [ "cat" ], stdin: input, wait: 5, deadline: 0.1)

    expect(Containers::DockerExecWithStdin).to have_received(:call)
      .with(container:, command: [ "cat" ], stdin: input, wait: 5, deadline: 0.1)
  end

  it "delegates network, image, and volume access through the remote connection" do
    allow(Docker::Network).to receive(:get).with("paid_agent", {}, connection).and_return(network)
    allow(Docker::Network).to receive(:create).with("paid_agent", { "Driver" => "bridge" }, connection).and_return(network)
    allow(Docker::Image).to receive(:create).with({ "fromImage" => "paid-agent:latest" }, nil, connection).and_return(image)
    allow(Docker::Volume).to receive(:get).with("paid-workspace-1", connection).and_return(volume)
    allow(Docker::Volume).to receive(:create).with("paid-workspace-1", { "Labels" => { "paid.managed" => "true" } }, connection).and_return(volume)
    allow(Docker::Volume).to receive(:all).with({}, connection).and_return([ volume ])

    expect(backend.get_network("paid_agent")).to eq(network)
    expect(backend.create_network("paid_agent", "Driver" => "bridge")).to eq(network)
    expect(backend.pull_image("fromImage" => "paid-agent:latest")).to eq(image)
    expect(backend.get_volume("paid-workspace-1")).to eq(volume)
    expect(backend.create_volume("paid-workspace-1", "Labels" => { "paid.managed" => "true" })).to eq(volume)
    expect(backend.list_volumes).to eq([ volume ])
  end

  # @spec LLM-ROUTING-013
  it "scopes network lookup and creation to the supplied deadline" do
    timed_connection = instance_double(Docker::Connection)
    allow(connection).to receive_messages(url: "tcp://worker-1.internal:2376", options: { read_timeout: 60 })
    allow(Docker::Connection).to receive(:new)
      .with("tcp://worker-1.internal:2376", { timeout: 0.1, connect_timeout: 0.1, read_timeout: 0.1, write_timeout: 0.1, retry_limit: 0 })
      .and_return(timed_connection)
    allow(Docker::Network).to receive_messages(get: network, create: network)

    backend.get_network("paid_agent", deadline: 0.1)
    backend.create_network("paid_agent", { "Driver" => "bridge" }, deadline: 0.1)

    expect(Docker::Network).to have_received(:get).with("paid_agent", {}, timed_connection)
    expect(Docker::Network).to have_received(:create).with("paid_agent", { "Driver" => "bridge" }, timed_connection)
  end

  # @spec CONTAINER-RUNTIME-060
  it "scopes container inspection to the supplied deadline" do
    timed_connection = instance_double(Docker::Connection)
    allow(connection).to receive_messages(url: "tcp://worker-1.internal:2376", options: { read_timeout: 60 })
    allow(Docker::Connection).to receive(:new)
      .with("tcp://worker-1.internal:2376", { timeout: 0.1, connect_timeout: 0.1, read_timeout: 0.1, write_timeout: 0.1, retry_limit: 0 })
      .and_return(timed_connection)
    allow(Docker::Container).to receive(:get).and_return(container)

    backend.get_container("abc123", deadline: 0.1)

    expect(Docker::Container).to have_received(:get).with("abc123", {}, timed_connection)
  end

  it "builds an image from a Dockerfile string via docker-api's string-body build API" do
    allow(Docker::Image).to receive(:build).with("FROM scratch", { t: "paid-agent:go" }, connection).and_return(image)

    expect(backend.build_image("FROM scratch", { t: "paid-agent:go" })).to eq(image)
  end

  it "accepts host keywords for shared volume cleanup paths" do
    allow(Docker::Volume).to receive(:get).with("paid-workspace-1", connection).and_return(volume)
    allow(Docker::Volume).to receive(:create)
      .with("paid-workspace-1", { "Labels" => { "paid.managed" => "true" } }, connection)
      .and_return(volume)

    expect(backend.get_volume("paid-workspace-1", host: "worker-1")).to eq(volume)
    expect(
      backend.create_volume("paid-workspace-1", { "Labels" => { "paid.managed" => "true" } }, host: "worker-1")
    ).to eq(volume)
  end

  # @spec CONTAINER-RUNTIME-091
  context "when deleting a remote volume" do
    let(:connection) { Docker::Connection.allocate }
    let(:default_connection) { Docker::Connection.allocate }
    let(:remote_volume) { Docker::Volume.new(connection, { "Name" => "paid-workspace-1" }) }

    before do
      allow(Docker).to receive(:connection).and_return(default_connection)
      allow(default_connection).to receive(:delete)
      allow(connection).to receive(:delete)
    end

    it "uses the owning connection even when the default daemon has the same name" do
      backend.delete_volume(remote_volume)

      expect(connection).to have_received(:delete).with("/volumes/paid-workspace-1").once
      expect(default_connection).not_to have_received(:delete)
    end

    it "reports a missing remote volume without deleting from the default daemon" do
      allow(connection).to receive(:delete).and_raise(Docker::Error::NotFoundError)

      expect { backend.delete_volume(remote_volume) }.to raise_error(Docker::Error::NotFoundError)
      expect(default_connection).not_to have_received(:delete)
    end

    it "propagates a remote failure rather than claiming cleanup succeeded" do
      allow(connection).to receive(:delete).and_raise(Docker::Error::DockerError, "volume is in use")

      expect { backend.delete_volume(remote_volume) }.to raise_error(Docker::Error::DockerError, "volume is in use")
      expect(default_connection).not_to have_received(:delete)
    end
  end

  it "requires mutual tls configuration" do
    expect {
      described_class.new(host: "worker-1.internal", tls_config: { client_cert: "/tmp/cert.pem" })
    }.to raise_error(ArgumentError, /REMOTE_DOCKER_KEY, REMOTE_DOCKER_CA/)
  end

  describe ".from_env" do
    around do |example|
      env_keys = %w[
        REMOTE_DOCKER_HOST
        REMOTE_DOCKER_IDENTIFIER
        REMOTE_DOCKER_CERT
        REMOTE_DOCKER_KEY
        REMOTE_DOCKER_CA
      ]
      original_env = ENV.to_h.slice(
        *env_keys
      )
      ENV["REMOTE_DOCKER_HOST"] = "worker-2.internal:2443"
      ENV["REMOTE_DOCKER_IDENTIFIER"] = "worker-2"
      ENV["REMOTE_DOCKER_CERT"] = "/certs/client.pem"
      ENV["REMOTE_DOCKER_KEY"] = "/certs/client-key.pem"
      ENV["REMOTE_DOCKER_CA"] = "/certs/ca.pem"
      example.run
    ensure
      env_keys.each { |key| ENV.delete(key) }
      original_env.each { |key, value| ENV[key] = value }
    end

    it "builds a backend from environment configuration" do
      backend = described_class.from_env

      expect(backend.identifier).to eq("worker-2")
      expect(backend.docker_url).to eq("tcp://worker-2.internal:2443")
    end
  end
end
