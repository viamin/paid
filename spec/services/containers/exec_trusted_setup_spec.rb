# frozen_string_literal: true

require "rails_helper"

# @spec CONTAINER-RUNTIME-060
RSpec.describe Containers::ExecTrustedSetup, :no_db do
  let(:container) { instance_double(Docker::Container, id: "owned-container") }
  let(:inspected) do
    instance_double(Docker::Container, info: {
      "Config" => { "Env" => [ "PATH=/workspace/bin", "BASH_ENV=/workspace/startup",
        "LD_PRELOAD=/workspace/preload.so", "TOKEN=private-value" ] }
    })
  end
  let(:backend) { instance_double(Containers::Backends::Base) }

  before do
    allow(backend).to receive_messages(get_container: inspected, exec_in_container: [ [], [], 0 ])
  end

  it "uses fresh inspection and clears inherited values for a bounded trusted root exec" do
    described_class.call(container: container, command: [ "sh", "-ec", "chown agent:agent /workspace" ], backend: backend)

    expect(backend).to have_received(:get_container).with("owned-container", deadline: 30)
    expect(backend).to have_received(:exec_in_container) do |target, command, **options|
      expect(target).to eq(inspected)
      expect(command).to eq([ "/bin/sh", "-ec", "chown agent:agent /workspace" ])
      expect(options).to include(user: "root", Privileged: true)
      expect(options[:deadline]).to be_between(0, 30)
      expect(options[:wait]).to eq(options[:deadline])
      env = options.fetch(:Env).to_h { |entry| entry.split("=", 2) }
      expect(env).to include("BASH_ENV" => "", "LD_PRELOAD" => "", "TOKEN" => "",
        "PATH" => "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
      expect(env.values).not_to include("private-value")
    end
  end

  it "preserves literal chown arguments while choosing its trusted executable" do
    described_class.call(container: container, command: [ "chown", "agent:agent", "/workspace/a b" ], backend: backend)

    expect(backend).to have_received(:exec_in_container).with(inspected,
      [ "/usr/bin/chown", "agent:agent", "/workspace/a b" ], hash_including(user: "root", Privileged: true))
  end

  it "deducts inspection time from the exec budget" do
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(100, 102)

    described_class.call(container: container, command: [ "chown", "agent:agent", "/workspace" ], backend: backend, timeout: 5)

    expect(backend).to have_received(:exec_in_container).with(inspected, anything,
      hash_including(deadline: 3, wait: 3))
  end

  it "does not execute after inspection exhausts the budget" do
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(100, 106)

    expect { described_class.call(container: container, command: [ "sh", "-c", "true" ], backend: backend, timeout: 5) }
      .to raise_error(Docker::Error::TimeoutError, /deadline/)
    expect(backend).not_to have_received(:exec_in_container)
  end

  it "refuses unavailable environment inspection" do
    allow(inspected).to receive(:info).and_return({})

    expect { described_class.call(container: container, command: [ "sh", "-c", "true" ], backend: backend) }
      .to raise_error(Docker::Error::DockerError, /environment/)
    expect(backend).not_to have_received(:exec_in_container)
  end

  it "rejects executable paths controlled by the workspace before backend I/O" do
    expect { described_class.call(container: container, command: [ "/workspace/chown", "agent:agent", "/workspace" ], backend: backend) }
      .to raise_error(ArgumentError, /executable/)
    expect(backend).not_to have_received(:get_container)
    expect(backend).not_to have_received(:exec_in_container)
  end

  [ 0, -1, Float::INFINITY ].each do |timeout|
    it "rejects invalid timeout #{timeout.inspect} before inspection" do
      expect { described_class.call(container: container, command: [ "sh", "-c", "true" ], backend: backend, timeout: timeout) }
        .to raise_error(ArgumentError, /timeout/)
      expect(backend).not_to have_received(:get_container)
    end
  end

  it "refuses malformed inherited environment metadata" do
    allow(inspected).to receive(:info).and_return("Config" => { "Env" => [ nil ] })

    expect { described_class.call(container: container, command: [ "sh", "-c", "true" ], backend: backend) }
      .to raise_error(Docker::Error::DockerError, /environment/)
    expect(backend).not_to have_received(:exec_in_container)
  end

  [ 1, nil ].each do |status|
    it "fails explicitly for an unsuccessful or unavailable exit status #{status.inspect}" do
      allow(backend).to receive(:exec_in_container).and_return([ [], [ "private diagnostic" ], status ])

      expect { described_class.call(container: container, command: [ "sh", "-c", "true" ], backend: backend) }
        .to raise_error(Docker::Error::DockerError, /Trusted setup (failed|exited)/) do |error|
          expect(error.message).not_to include("private diagnostic")
        end
    end
  end

  it "retains trusted setup stderr for callers that provide contextual errors" do
    allow(backend).to receive(:exec_in_container).and_return([ [], [ "write error" ], 1 ])

    expect { described_class.call(container: container, command: [ "sh", "-c", "true" ], backend: backend) }
      .to raise_error(described_class::ExecutionError, "Trusted setup exited with 1") do |error|
        expect(error.stderr).to eq("write error")
      end
  end
end
