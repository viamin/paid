# frozen_string_literal: true

require_relative "../../bin/lib/rolling_worker_handoff"

# Preserve the existing Python fixtures' simulated process events while the
# generation manager still uses them. All file operations run in the controller.
class RollingWorkerHandoffFixture < Paid::WorkerAdmission::RollingWorkerHandoff
  def initialize(options, output)
    @output = output
    super(options.fetch("directory"), options.fetch("old"), options.fetch("new"),
      compatible_workflows: options.fetch("compatible"))
  end

  private

  def observe(name, *arguments)
    @output.write(JSON.generate(event: name, arguments:) + "\n")
    reply = JSON.parse($stdin.readline)
    raise Paid::WorkerAdmission::AdmissionError, reply["error"] if reply.key?("error")

    reply["result"]
  end

  def inspect_process(pid) = observe("inspect_process", pid)
  def stop_process(worker) = observe("stop_process", worker)
  def check_cohort(workers) = observe("check_cohort", workers)
  def check_services(old, target) = observe("check_services", old, target)
  def check_source(worker, _) = observe("check_source", worker)
  def gate_quiescent?(worker, _) = observe("check_gate_quiescence", worker)

  def new_requests(action)
    observe("release") if action == :release
    super
  end
end

begin
  output = $stdout
  output.sync = true
  options = JSON.parse($stdin.readline)
  controller = RollingWorkerHandoffFixture.new(options, output)
  result = if options.key?("paths")
    controller.snapshot(options.fetch("paths"))
  else
    controller.run(options.fetch("timeout"), rollback: options.fetch("rollback"))
  end
  output.write(JSON.generate(result:) + "\n")
rescue StandardError => error
  output.write(JSON.generate(error: error.message, type: error.class.name) + "\n")
end
