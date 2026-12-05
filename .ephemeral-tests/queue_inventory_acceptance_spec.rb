# frozen_string_literal: true

require "rails_helper"
require "open3"
require "json"

RSpec.describe "Actual queue inventory acceptance", :no_db do
  # @spec TEST-SUITE-050
  it "rejects an unregistered job and passes its explicit maintenance registration" do
    job = Rails.root.join("app/jobs/early_queue_inventory_probe_job.rb")
    inventory = Rails.root.join("spec/config/application_job_queue_priority_spec.rb")
    original = inventory.binread
    raise "Acceptance job already exists" if job.exist?

    begin
      job.write("class EarlyQueueInventoryProbeJob < ApplicationJob\n  queue_as :maintenance\nend\n")
      unregistered = run_inventory("unregistered")
      expect(unregistered.fetch("summary").fetch("example_count")).to eq(2)
      expect(unregistered.fetch("summary").fetch("failure_count")).to eq(1)
      failure = unregistered.fetch("examples").find { |example| example.fetch("status") == "failed" }
      expect(failure.fetch("exception").fetch("message")).to include("EarlyQueueInventoryProbeJob")

      registration = original.sub("maintenance: %w[", "maintenance: %w[\n        EarlyQueueInventoryProbeJob")
      raise "Registration anchor missing" if registration == original

      inventory.write(registration)
      registered = run_inventory("registered")
      expect(registered.fetch("summary").fetch("example_count")).to eq(2)
      expect(registered.fetch("summary").fetch("failure_count")).to eq(0)
    ensure
      inventory.binwrite(original)
      job.delete if job.exist?
    end
  end

  def run_inventory(name)
    report = Rails.root.join("tmp/test_prof/queue-inventory-#{name}.json")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    output, error, status = Open3.capture3(
      { "DEPENDENCY_SETUP_MAX_ATTEMPTS" => "1", "DEPENDENCY_SETUP_TIMEOUT" => "90s" },
      "bin/retry-with-process-group",
      "bin/rspec", "--options", "/dev/null", "--format", "json", "--out", report.to_s,
      "spec/config/application_job_queue_priority_spec.rb"
    )
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    raise "Inventory report missing: #{output}\n#{error}" unless report.file?

    puts "ACTUAL_QUEUE_INVENTORY #{name} exit=#{status.exitstatus} elapsed=#{elapsed.round(3)}s"
    JSON.parse(report.read)
  end
end
