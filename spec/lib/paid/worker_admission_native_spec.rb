# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require "timeout"

RSpec.describe "Native Temporal slot lifecycle" do # rubocop:disable RSpec/DescribeClass
  let(:script) { File.expand_path("../../fixtures/worker_admission_native.rb", __dir__) }

  # @spec TEMPORAL-ORCHESTRATION-024
  it "keeps the native subprocess fixture out of automatically loaded Rails support" do
    root = File.expand_path("../../..", __dir__)
    expect(Dir[File.join(root, "spec/support/**/*.rb")]).not_to include(script)
  end

  # @spec TEMPORAL-ORCHESTRATION-024
  it "completes heartbeat and GC contention, cancellation, and admission release" do
    output, status = native_result(script, timeout: 120)

    expect(status.success?).to be(true), output
    expect(output).to include('"workflows_completed":32', '"cancellation":true', '"admission_released":true')
  end

  # @spec TEMPORAL-ORCHESTRATION-036
  it "keeps polling through heartbeat and slot-used notification overlap at the poll operating profile" do
    profile_script = File.expand_path("../../fixtures/worker_admission_operating_profile.rb", __dir__)
    output, status = native_result(profile_script, timeout: 240)

    expect(status.success?).to be(true), output
    expect(output).to include('"role":"poll"', '"workflow_slots":4', '"activity_slots":2',
      '"workflow_task_polls":4', '"activity_task_polls":2', '"workflows_completed":24',
      '"post_overlap_completed":8', '"admission_released":true')
  end

  # @spec TEMPORAL-ORCHESTRATION-021
  it "acknowledges both live idle roles before shutting down either worker" do
    idle_script = File.expand_path("../../fixtures/worker_admission_idle.rb", __dir__)
    output, status = native_result(idle_script, timeout: 180)

    expect(status.success?).to be(true), output
    expect(output).to include('"idle_acknowledged":true', '"workers_stayed_live":true', '"post_shutdown_released":true')
  end

  # @spec TEMPORAL-ORCHESTRATION-028
  it "serves replacement work while a fenced original retains its activity and shared lease" do
    serving_script = File.expand_path("../../fixtures/worker_admission_serving.rb", __dir__)
    output, status = native_result(serving_script, timeout: 180)

    expect(status.success?).to be(true), output
    expect(output).to include('"replacement_workflows_completed":8', '"original_activity_preserved":true')
  end

  # @spec TEMPORAL-ORCHESTRATION-028
  it "recovers a deleted gate after native remote and local owners finish without cancellation" do
    recovery_script = File.expand_path("../../fixtures/worker_admission_recovery.rb", __dir__)
    output, status = native_result(recovery_script, timeout: 240)

    expect(status.success?).to be(true), output
    expect(output).to include('"deleted_gate_recovered":true', '"remote_preserved":true',
      '"local_preserved_through_heartbeat":true', '"replacement_completed":true')
  end

  def native_result(path, timeout:)
    output = +""
    status = nil
    Open3.popen2e(RbConfig.ruby, path, pgroup: true) do |input, stream, waiter|
      input.close
      begin
        Timeout.timeout(timeout) do
          output << stream.read
          status = waiter.value
        end
      ensure
        if waiter.alive?
          Process.kill("KILL", -waiter.pid)
          waiter.join
        end
      end
    end

    [ output, status ]
  end
end
