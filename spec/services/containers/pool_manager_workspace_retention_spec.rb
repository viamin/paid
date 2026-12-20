# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::PoolManager do # @spec CONTAINER-RUNTIME-092
  include_context "with stable project"

  let(:run) { create(:agent_run, :failed, project:, started_at: 1.minute.ago, container_id: "owner") }
  let(:entry) { create(:container_pool_entry, :claimed, project:, agent_run: run, container_id: "owner", container_host: "local") }
  let(:container) { instance_double(Docker::Container, info: { "State" => { "Running" => false } }) }
  let(:volume) { instance_double(Docker::Volume) }
  let(:backend) { instance_double(Containers::Backends::Base, identifier: "local", get_container: container, delete_container: true, get_volume: volume, delete_volume: true) }

  before { allow(Containers).to receive(:backend_for).with("local").and_return(backend) }

  it "removes the failed runtime but preserves its pool owner and volume until expiry" do
    manager = described_class.new(project:)
    manager.remove_entry(entry, force: true)
    expect(backend).to have_received(:delete_container).with(container, force: true, v: true)
    expect(backend).not_to have_received(:delete_volume)
    expect(entry.reload).to be_present

    travel_to(run.reload.container_retained_until + 1.minute) do
      manager.remove_entry(entry, force: true)
      expect(backend).to have_received(:delete_volume).with(volume)
      expect(ContainerPoolEntry.exists?(entry.id)).to be(false)
    end
  end
end
