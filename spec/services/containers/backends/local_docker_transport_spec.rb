# frozen_string_literal: true

require "spec_helper"
require "active_support/core_ext/numeric/time"
require "json"
require "socket"
require "timeout"
require "tmpdir"
require_relative "../../../../app/services/containers/backends/base"
require_relative "../../../../app/services/containers/backends/local_docker"

RSpec.describe Containers::Backends::LocalDocker, :no_db do
  subject(:backend) { described_class.new(identifier: "local") }

  let(:image_id) { "sha256:#{'c' * 64}" }

  around do |example|
    config = WebMock::Config.instance if defined?(WebMock)
    previous = config&.allow
    config.allow = Array(previous) + [ ->(uri) { uri.host == "unix" } ] if config
    example.run
  ensure
    config.allow = previous if config
  end

  def accept_request(server)
    socket = server.accept
    headers = +""
    loop do
      line = socket.gets
      break if line.nil? || line == "\r\n"

      headers << line
    end
    length = headers[/Content-Length:\s*(\d+)/i, 1].to_i
    socket.read(length) if length.positive?
    [ socket, headers ]
  end

  def write_response(socket, id)
    body = JSON.generate("Id" => id)
    socket.write("HTTP/1.1 201 Created\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
  end

  def with_commit_call(deadline: nil, read_timeout: 0.01)
    Dir.mktmpdir do |directory|
      path = File.join(directory, "docker.sock")
      server = UNIXServer.new(path)
      request = Queue.new
      reply = Queue.new
      committed_image = image_id
      handler = Thread.new do
        socket, = accept_request(server)
        write_response(socket, "b" * 64)
        socket.close
        socket, headers = accept_request(server)
        request << headers
        reply.pop
        write_response(socket, committed_image)
      rescue IOError, SystemCallError
        nil
      ensure
        socket&.close
      end
      setup = Docker::Connection.new("unix://#{path}", read_timeout: 1, retry_limit: 0)
      container = Docker::Container.create({ "Image" => "fixture-only" }, setup)
      original = Docker::Connection.new("unix://#{path}", read_timeout: read_timeout, retry_limit: 0)
      container.connection = original
      client = Thread.new do
        backend.commit_container(container, deadline: deadline)
      rescue Docker::Error::TimeoutError => error
        error
      end
      headers = Timeout.timeout(2) { request.pop }
      yield(container: container, original: original, client: client, request: headers, reply: reply)
    ensure
      reply << true if reply
      client&.kill&.join
      server&.close
      handler&.kill&.join
    end
  end

  # @spec CONTAINER-RUNTIME-064
  it "allows a commit response beyond the inherited read timeout within its budget" do
    with_commit_call(deadline: 1) do |call|
      expect(call.fetch(:request)).to start_with("POST /commit?")
      expect(call.fetch(:client).join(0.1)).to be_nil
      expect(call.fetch(:container).connection.options).to include(timeout: 1, read_timeout: 1)
      call.fetch(:reply) << true

      expect(Timeout.timeout(2) { call.fetch(:client).value }.id).to eq(image_id)
      expect(call.fetch(:container).connection).to equal(call.fetch(:original))
      expect(call.fetch(:original).options).to include(read_timeout: 0.01)
    end
  end

  # @spec CONTAINER-RUNTIME-064
  it "still bounds a stalled commit by the supplied request budget" do
    with_commit_call(deadline: 0.03, read_timeout: 1) do |call|
      error = Timeout.timeout(1) { call.fetch(:client).value }
      expect(error).to be_a(Docker::Error::TimeoutError)
      expect(error.message).to include("request timeout")
      expect(call.fetch(:container).connection).to equal(call.fetch(:original))
    end
  end

  # @spec CONTAINER-RUNTIME-064
  it "retains the original read timeout when no operation budget is supplied" do
    with_commit_call do |call|
      expect(Timeout.timeout(1) { call.fetch(:client).value }).to be_a(Docker::Error::TimeoutError)
      expect(call.fetch(:container).connection).to equal(call.fetch(:original))
    end
  end
end
