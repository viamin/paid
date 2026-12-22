# frozen_string_literal: true

require "rails_helper"

RSpec.describe ApplicationHelper, :no_db, type: :helper do
  # @spec AGENT-RUNS-INDEX-006
  describe "#agent_run_environment_display" do
    def run(status, host)
      Struct.new(:status, :container_host).new(status, host)
    end

    it "shows the recorded local and remote hosts" do
      expect(helper.agent_run_environment_display(run("running", "local"))).to eq("local")
      expect(helper.agent_run_environment_display(run("running", "hetzner-trial"))).to eq("hetzner-trial")
    end

    it "retains a historical host without consulting the host catalog" do
      expect(helper.agent_run_environment_display(run("completed", "retired-remote"))).to eq("retired-remote")
    end

    it "does not present a queued default or requested host as an execution" do
      expect(helper.agent_run_environment_display(run("queued", "local"))).to eq("Not assigned")
      expect(helper.agent_run_environment_display(run("queued", "hetzner-trial"))).to eq("Not assigned")
    end

    it "distinguishes pending placement from missing historical evidence" do
      expect(helper.agent_run_environment_display(run("running", nil))).to eq("Not assigned")
      expect(helper.agent_run_environment_display(run("rate_limited", nil))).to eq("Not assigned")
      expect(helper.agent_run_environment_display(run("failed", ""))).to eq("Unknown")
    end

    it "treats a lightweight completed-run display object as historically unknown" do
      run_without_host = Struct.new(:status).new("completed")

      expect(helper.agent_run_environment_display(run_without_host)).to eq("Unknown")
    end
  end
end
