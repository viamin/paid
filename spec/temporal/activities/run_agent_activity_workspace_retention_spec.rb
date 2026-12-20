# frozen_string_literal: true

require "rails_helper"

RSpec.describe Activities::RunAgentActivity do # @spec CONTAINER-RUNTIME-092
  include_context "with stable project"

  let(:activity) { described_class.new }
  let(:run) { create(:agent_run, :running, project:, container_id: "owner") }

  def recover
    activity.send(:recover_container_for_fallback!, agent_run: run, runner: "codex",
      error_type: "timeout", error_message: "execution failed", fallback_remaining: [ "claude" ])
  end

  before { allow(activity).to receive(:reprovision_container_for_fallback!) }

  it "does not re-clone over uninspected preserved work" do
    Containers::RetainFailedWorkspace.call(agent_run: run, container_id: "owner", reason: "timeout")

    expect(recover).to be(false)
    expect(activity).not_to have_received(:reprovision_container_for_fallback!)
    expect(run.reload.status).to eq("running")
  end

  it "keeps fallback available for an unstarted failure without retained work" do
    run.update!(started_at: nil)
    expect(recover).to be(true)
    expect(activity).to have_received(:reprovision_container_for_fallback!).with(run)
  end
end
