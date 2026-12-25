# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::ApiRunnerHost do
  let(:account) { create(:account) }
  let(:project) { create(:project, account: account) }
  let(:registry_class) do
    Class.new do
      attr_reader :api_key_default_host

      def initialize(api_key_default_host:, hosts:)
        @api_key_default_host = api_key_default_host
        @hosts = hosts
      end

      def host(identifier)
        @hosts[identifier]
      end
    end
  end

  # @spec CONTAINER-RUNTIME-089
  it "returns a configured persisted account preference ahead of the deployment default" do
    account.tenant_setting!.update_column(:api_runner_docker_host_identifier, "remote")
    registry = registry_class.new(api_key_default_host: "local", hosts: { "remote" => Object.new })

    expect(described_class.for(project:, registry:)).to eq("remote")
  end

  # @spec CONTAINER-RUNTIME-089
  it "fails clearly when a persisted preference is no longer configured at runtime" do
    account.tenant_setting!.update_column(:api_runner_docker_host_identifier, "removed")
    registry = registry_class.new(api_key_default_host: "local", hosts: {})

    expect { described_class.for(project:, registry:) }
      .to raise_error(ArgumentError, /account API runner host "removed" is not configured/)
  end
end
