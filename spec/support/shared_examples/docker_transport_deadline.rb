# frozen_string_literal: true

# @spec CONTAINER-RUNTIME-082
RSpec.shared_examples "bounded Docker HTTP transport" do
  let(:connection_options) { [] }
  let(:transport_fixture_id) { "transport-budget-fixture" }
  let(:original_transport) do
    Docker::Connection.new("http://local-docker.test", read_timeout: 60)
  end

  before do
    allow(Docker::Connection).to receive(:new).and_wrap_original do |original, url, options = {}|
      connection_options << options
      original.call(url, options)
    end
    allow(Docker).to receive(:connection).and_return(original_transport)
    mock_docker_response(:get, "/containers/#{transport_fixture_id}/json") do
      { status: 200, body: JSON.generate("Id" => transport_fixture_id) }
    end
  end

  def mock_docker_response(method, path, &response)
    stub_request(method, %r{\A#{Regexp.escape("#{transport_url}#{path}")}(?:\?.*)?\z}).to_return { yield }
  end

  def transport_url
    return "http://local-docker.test" unless backend.remote?

    backend.docker_url.sub("tcp://", "https://")
  end

  def scoped_connection_options
    connection_options.reverse.find { |options| options[:timeout] }
  end

  it "allows an admitted request longer than Excon's inherited phase limits" do
    connection = backend.remote? ? backend.connection : original_transport
    before = connection.options.dup

    backend.get_container(transport_fixture_id, deadline: 500)

    expect(scoped_connection_options).to include(
      timeout: 500, connect_timeout: 500, read_timeout: 500,
      write_timeout: 500, retry_limit: 0
    )
    expect(connection.options).to eq(before)
    expect(scoped_connection_options).to include(before.slice(:client_cert, :client_key, :ssl_ca_file, :scheme))
  end

  it "applies a fractional remaining budget to every transport phase" do
    backend.get_container(transport_fixture_id, deadline: 0.125)

    expect(scoped_connection_options).to include(
      timeout: 0.125, connect_timeout: 0.125, read_timeout: 0.125,
      write_timeout: 0.125, retry_limit: 0
    )
  end

  it "preserves the original options when no deadline is supplied" do
    connection = backend.remote? ? backend.connection : original_transport
    before = connection.options.dup
    backend.get_container(transport_fixture_id)

    expect(connection.options).to eq(before)
  end

  it "does not retry a timed-out request" do
    mock_docker_response(:get, "/containers/#{transport_fixture_id}/json") do
      raise Excon::Errors::Timeout, "fixture read timeout"
    end

    expect { backend.get_container(transport_fixture_id, deadline: 0.125) }
      .to raise_error(Docker::Error::TimeoutError, "fixture read timeout")
    expect(a_request(:get, "#{transport_url}/containers/#{transport_fixture_id}/json")).to have_been_made.once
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
