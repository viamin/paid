# frozen_string_literal: true

require "rspec"
require "open3"
require "tmpdir"
require_relative "../../../bin/lib/worker_admission_slot_supplier"

RSpec.describe "Rolling worker handoff" do # rubocop:disable RSpec/DescribeClass
  let(:root) { File.expand_path("../../..", __dir__) }
  let(:profiles) { { "agent" => profile } }
  let(:profile) do
    { "workflow_slots" => 4, "activity_slots" => 2, "local_activity_slots" => 2,
      "workflow_task_polls" => 4, "activity_task_polls" => 2 }
  end

  # @spec TEMPORAL-ORCHESTRATION-028
  it "preserves active ownership through handoff, interruption and rollback" do
    output, status = Open3.capture2e(
      { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", File.join(root, "spec/support/rolling_worker_handoff_cases.py")
    )
    expect(status.success?).to be(true), output
    expect(output).to include("OK")
  end

  # @spec TEMPORAL-ORCHESTRATION-027 TEMPORAL-ORCHESTRATION-028
  it "verifies Ruby boot pool and gate identities with the Python controller" do
    Dir.mktmpdir("boot-identity") do |directory|
        identity = Paid::WorkerAdmission.boot_identity(workspace: root, revision: "a" * 40, profiles:,
        slot_pool_directory: directory, readiness_file: File.join(directory, "ready"),
        slot_pool_identity: Paid::WorkerAdmission.slot_pool_identity(directory:, profiles:),
        deployment_revision: "source", service_identity: "b" * 64)
      source = <<~PYTHON
        import json,sys
        from rolling_worker_handoff import pool_check,file_identity
        value=json.load(sys.stdin)
        pool_check(value['slot_pool'],'agent',value['profiles']['agent'])
        gate=value['admission_gate']
        file_identity(gate['readiness_file']+'.admission.lock',(gate['device'],gate['inode']))
        print('verified')
      PYTHON
      output, status = Open3.capture2e(
        { "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
        "python3", "-c", source, stdin_data: JSON.generate(identity)
      )
      expect(status.success?).to be(true), output
      expect(output).to include("verified")
    end
  end
end
