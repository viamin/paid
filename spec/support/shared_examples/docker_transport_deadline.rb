# frozen_string_literal: true

# @spec CONTAINER-RUNTIME-076
RSpec.shared_examples "bounded Docker HTTP transport" do
  let(:http_requests) { [] }
  let(:http_stubs) { [] }
  let!(:original_excon_mock) { Excon.defaults[:mock] }
  let(:transport_fixture_id) { "transport-budget-fixture" }
  let(:original_transport) do
    Docker::Connection.new("unix:///tmp/unused-docker-socket", read_timeout: 60)
  end

  before do
    allow(Docker::Connection).to receive(:new).and_call_original
    Excon.defaults[:mock] = true
    allow(Docker).to receive(:connection).and_return(original_transport)
    mock_docker_response(:get, "/containers/#{transport_fixture_id}/json") do
      { status: 200, body: JSON.generate("Id" => transport_fixture_id) }
    end
  end

  after do
    http_stubs.each { |request| Excon.unstub(request) }
    Excon.defaults[:mock] = original_excon_mock
  end

  def mock_docker_response(method, path, &response)
    request = { method: method, path: path }
    http_stubs << request
    Excon.stub(request, lambda do |parameters|
      http_requests << parameters
      response.call
    end)
  end

  it "allows an admitted request longer than Excon's inherited phase limits" do
    connection = backend.remote? ? backend.connection : original_transport
    before = connection.options.dup

    backend.get_container(transport_fixture_id, deadline: 500)

    expect(http_requests.last).to include(
      timeout: 500, connect_timeout: 500, read_timeout: 500,
      write_timeout: 500, retry_limit: 0
    )
    expect(connection.options).to eq(before)
    expect(http_requests.last).to include(before.slice(:client_cert, :client_key, :ssl_ca_file, :scheme))
  end

  it "applies a fractional remaining budget to every transport phase" do
    backend.get_container(transport_fixture_id, deadline: 0.125)

    expect(http_requests.last).to include(
      timeout: 0.125, connect_timeout: 0.125, read_timeout: 0.125,
      write_timeout: 0.125, retry_limit: 0
    )
  end

  it "preserves the original options when no deadline is supplied" do
    connection = backend.remote? ? backend.connection : original_transport
    before = connection.options.dup
    expected = Excon.new(connection.url, connection.options).data

    backend.get_container(transport_fixture_id)

    keys = %i[timeout connect_timeout read_timeout write_timeout retry_limit]
    expect(http_requests.last.slice(*keys)).to eq(expected.slice(*keys))
    expect(connection.options).to eq(before)
  end

  it "does not retry a timed-out request" do
    Excon.unstub(http_stubs.first)
    mock_docker_response(:get, "/containers/#{transport_fixture_id}/json") do
      raise Excon::Errors::Timeout, "fixture read timeout"
    end

    expect { backend.get_container(transport_fixture_id, deadline: 0.125) }
      .to raise_error(Docker::Error::TimeoutError, "fixture read timeout")
    expect(http_requests.size).to eq(1)
  end

  it "restores the container connection when a scoped operation fails" do
    actual_container = backend.get_container(transport_fixture_id)
    connection = actual_container.connection
    before = connection.options.dup
    mock_docker_response(:post, "/containers/#{transport_fixture_id}/start") do
      raise Excon::Errors::Timeout, "fixture start timeout"
    end

    expect { backend.start_container(actual_container, deadline: 0.125) }
      .to raise_error(Docker::Error::TimeoutError, "fixture start timeout")
    expect(actual_container.connection).to equal(connection)
    expect(connection.options).to eq(before)
  end
end
