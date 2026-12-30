# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::RemoteAgentExec, :no_db do # @spec CONTAINER-RUNTIME-095
  let(:backend) { instance_double(Containers::Backends::RemoteDocker) }
  let(:connection) { instance_double(Docker::Connection) }
  let(:container) { instance_double(Docker::Container, connection:, id: "owner") }
  let(:execution) { instance_double(Docker::Exec, id: "exec-1") }
  let(:delivered) { [] }

  def execute
    described_class.call(backend:, container:, command: [ "agent" ], stdin: StringIO.new("input"), wait: 30) do |stream, bytes|
      delivered << [ stream, bytes ]
    end
  end

  def packet(stdout, stderr)
    [ [ [ stdout.bytesize, stderr.bytesize ].pack("N2"), stdout ], [ stderr ], 0 ]
  end

  before do
    allow(described_class).to receive(:new).and_wrap_original do |constructor, *args|
      transport = constructor.call(*args)
      allow(transport).to receive(:sleep)
      transport
    end
    allow(Containers::DockerExecWithStdin).to receive(:call).and_return([ [], [], 0 ])
    allow(connection).to receive_messages(url: "tcp://docker:2376", options: { scheme: "https" })
    allow(Docker::Connection).to receive(:new).and_return(connection)
    allow(Docker::Exec).to receive(:create).and_return(execution)
    allow(connection).to receive(:post)
    allow(Containers::DockerExecWithStdin).to receive(:inspect_exec).and_return(
      { running: true, exit_code: nil }, { running: false, exit_code: 7 })
    allow(backend).to receive(:exec_in_container).and_return(packet("first", "warn"), packet("second", "ing"), packet("", ""))
  end

  it "reads only the missing suffix and returns the original exec's exit status" do
    reads = [ packet("first", "warn"), :reset, packet("second", "ing"), packet("", "") ]
    allow(backend).to receive(:exec_in_container) do
      result = reads.shift
      raise Excon::Error::Socket.new(Errno::ECONNRESET.new) if result == :reset

      result
    end
    expect(execute).to eq([ [ "first", "second" ], [ "warn", "ing" ], 7 ])
    expect(delivered).to eq([ [ :stdout, "first" ], [ :stderr, "warn" ], [ :stdout, "second" ], [ :stderr, "ing" ] ])
    expect(Containers::DockerExecWithStdin).to have_received(:call).once
    expect(connection).to have_received(:post).once
    expect(Docker::Exec).to have_received(:create).once
    expect(backend).to have_received(:exec_in_container).with(anything, array_including("5", "4"), hash_including(:deadline)).twice
    expect(backend).to have_received(:exec_in_container).with(anything, array_including("rm", "-f"), hash_including(:deadline)).once
  end

  it "does not replay the command when the output copy is unavailable" do
    allow(backend).to receive(:exec_in_container).and_return([ [], [], 1 ])
    expect { execute }.to raise_error(Containers::DockerExecWithStdin::InterruptedExec) do |error|
      expect(error.diagnostics).to include(operation: "read_output", attempts: 3, reader_exit_code: 1,
        running: true, exit_code: nil)
    end
    expect(Containers::DockerExecWithStdin).to have_received(:call).once
  end

  it "drains a terminal exec without depending on later Docker inspections" do
    allow(Containers::DockerExecWithStdin).to receive(:inspect_exec).and_return({ running: false, exit_code: 7 })
    expect(execute.last).to eq(7)
    expect(Containers::DockerExecWithStdin).to have_received(:inspect_exec).once
  end

  it "delivers complete UTF-8 characters on both channels without changing byte offsets" do
    allow(backend).to receive(:exec_in_container).and_return(
      packet("a\xe2".b, "\xf0\x9f".b), packet("\x82\xac".b, "\x98\x80".b), packet("", ""))
    stdout, stderr, = execute
    expect(stdout.join.b).to eq("a€".b)
    expect(stderr.join.b).to eq("😀".b)
    expect(delivered.map { |_, chunk| chunk.dup.force_encoding("UTF-8").scrub }.join).to eq("a€😀")
    expect(backend).to have_received(:exec_in_container).with(anything, array_including("2", "2"), hash_including(:deadline))
  end

  it "rejects a shortened file even when the supervisor completed successfully" do
    Dir.mktmpdir do |directory|
      prefix = File.join(directory, "exec")
      File.binwrite(prefix + ".in", "input")
      _, _, status = Open3.capture3("python3", "-c", described_class::SUPERVISOR, prefix, "100",
        "python3", "-c", "print('stdout'); import sys; print('stderr', file=sys.stderr)")
      expect(status).to be_success
      reader = [ "python3", "-c", described_class::READ_OUTPUT, prefix, "100", "1", "0", "0" ]
      expect(Open3.capture3(*reader).last).to be_success
      File.truncate(prefix + ".out", 1)
      expect(Open3.capture3(*reader).last).not_to be_success
    end
  end

  it "records the underlying inspection error without leaking the response or losing the last state" do
    allow(Containers::DockerExecWithStdin).to receive(:inspect_exec).and_call_original
    allow(connection).to receive(:get).and_invoke(->(*) { { Running: true }.to_json },
      ->(*) { raise Excon::Error::Socket.new(Errno::ECONNRESET.new("private")) })
    allow(Rails.logger).to receive(:warn)
    expect { execute }.to raise_error(Containers::DockerExecWithStdin::InterruptedExec) do |error|
      expect(error.diagnostics).to include(operation: "inspect_exec", attempts: 3,
        error_class: "Errno::ECONNRESET", running: true, exit_code: nil)
      expect(error.diagnostics.to_json).not_to include("private")
    end
    expect(Rails.logger).to have_received(:warn).with(hash_including(operation: "inspect_exec",
      attempts: 3, error_class: "Errno::ECONNRESET", exec_id: "exec-1"))
    expect(connection).to have_received(:post).once
  end

  it "never substitutes a successful reader status for an unknown original result" do
    allow(Containers::DockerExecWithStdin).to receive(:inspect_exec).and_return({ running: nil, exit_code: nil })
    expect { execute }.to raise_error(Containers::DockerExecWithStdin::InterruptedExec)
    expect(Containers::DockerExecWithStdin).to have_received(:call).once
  end

  it "does not start an agent after a short upload" do
    allow(Containers::DockerExecWithStdin).to receive(:call).and_return([ [], [], 1 ])
    expect { execute }.to raise_error(Containers::DockerExecWithStdin::InterruptedExec)
    expect(connection).not_to have_received(:post)
  end

  it "removes staged input if Docker fails to create the detached exec" do
    allow(Docker::Exec).to receive(:create).and_raise(Docker::Error::ServerError)
    expect { execute }.to raise_error(Containers::DockerExecWithStdin::InterruptedExec)
    expect(connection).not_to have_received(:post)
    expect(backend).to have_received(:exec_in_container).with(anything,
      array_including("rm", /\.in\z/), hash_including(:deadline)).once
  end

  it "reports an exhausted output limit without retrying a permanent reader failure" do
    allow(Containers::DockerExecWithStdin).to receive(:inspect_exec).and_return({ running: false, exit_code: 0 })
    allow(backend).to receive(:exec_in_container).and_return([ [], [], described_class::OUTPUT_LIMIT_STATUS ])
    expect { execute }.to raise_error(Containers::DockerExecWithStdin::InterruptedExec) do |error|
      expect(error.diagnostics).to include(reason: "output_limit", reader_exit_code: 42, exit_code: 0, attempts: 1)
    end
    expect(backend).to have_received(:exec_in_container).once
  end

  it "inspects a lost launch response without issuing another start" do
    allow(connection).to receive(:post).and_raise(Excon::Error::Socket.new(Errno::ECONNRESET.new))
    allow(Containers::DockerExecWithStdin).to receive(:inspect_exec).and_return({ running: false, exit_code: 0 })
    expect(execute.last).to eq(0)
    expect(connection).to have_received(:post).once
    expect(Containers::DockerExecWithStdin).to have_received(:inspect_exec)
      .with(connection, "exec-1", kind_of(Float), strict: true).at_least(:once)
  end

  it "fails closed when the command ended without the complete output marker" do
    allow(Containers::DockerExecWithStdin).to receive(:inspect_exec).and_return({ running: false, exit_code: 0 })
    allow(backend).to receive(:exec_in_container).and_return([ [], [], 1 ])
    expect { execute }.to raise_error(Containers::DockerExecWithStdin::InterruptedExec)
    expect(delivered).to be_empty
  end

  it "retries a short response before delivering any of its bytes" do
    allow(Containers::DockerExecWithStdin).to receive(:inspect_exec).and_return({ running: false, exit_code: 0 })
    truncated = packet("first", "warn")
    truncated.first.pop
    allow(backend).to receive(:exec_in_container).and_return(truncated, packet("first", "warn"), packet("", ""))
    expect(execute.last).to eq(0)
    expect(delivered).to eq([ [ :stdout, "first" ], [ :stderr, "warn" ] ])
    expect(connection).to have_received(:post).once
  end
end
