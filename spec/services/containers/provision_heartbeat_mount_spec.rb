# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::Provision, :no_db do
  let(:project) { double(id: 42) }
  let(:backend) { instance_double(Containers::Backends::Base, supports_host_paths?: false, identifier: "swarm") }
  let(:service) do
    described_class.new(project: project, backend: backend).tap do |instance|
      allow(instance).to receive_messages(options: described_class::DEFAULTS, container_network: "paid_agent")
    end
  end

  it "uses tmpfs for /paid-heartbeat when the backend cannot mount host paths" do
    host_config = service.send(:host_config)
    expect(host_config.fetch("Tmpfs")).to include(
      described_class::HEARTBEAT_MOUNT_POINT => "size=1048576,mode=0777"
    )
    expect(host_config.fetch("Binds").grep(/paid-heartbeat/)).to be_empty
  end

  it "rejects host-backed worktrees when the backend cannot mount host paths" do
    Dir.mktmpdir("worktree") do |path|
      allow(service).to receive(:host_worktree_path).and_return(path)
      expect { service.send(:prepare_workspace!) }
        .to raise_error(Containers::Provision::ProvisionError, /does not support host-backed worktree paths/)
    end
  end

  [ true, false ].each do |host_paths|
    it "ignores host credential directories with supports_host_paths=#{host_paths}" do # @spec SUBSCRIPTION-RUNNER-AUTH-020
      allow(backend).to receive(:supports_host_paths?).and_return(host_paths)
      Dir.mktmpdir("retired-host-auth") do |path|
        %w[.credentials.json auth.json oauth_creds.json config.json].each do |file|
          File.write(File.join(path, file), '{"token":"host-secret"}')
          expect(File).not_to receive(:read).with(File.join(path, file))
        end
        allow(ENV).to receive(:[]).and_call_original
        %w[CLAUDE_CONFIG_DIR CODEX_CONFIG_DIR CODEX_HOME GEMINI_CONFIG_DIR COPILOT_HOME COPILOT_CONFIG_DIR].each do |key|
          allow(ENV).to receive(:[]).with(key).and_return(path)
        end

        expect(service.send(:subscription_auth?)).to be(false)
        expect(service.send(:host_config).fetch("Binds")).to be_empty
      end
    end
  end
end
