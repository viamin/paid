# frozen_string_literal: true

require "rspec"
require "open3"

RSpec.describe "Overmind status validation" do # rubocop:disable RSpec/DescribeClass
  table = "PROCESS PID STATUS\nworker_poll 10 running\nworker_agent 20 running\n"
  {
    "native output" => [ table, true ],
    "gem tmux preamble" => [ "/usr/bin/tmux\n#{table}", true ],
    "other tmux location" => [ "/opt/bin/tmux\n#{table}", true ],
    "unknown preamble" => [ "warning\n#{table}", false ],
    "other executable" => [ "/usr/bin/other\n#{table}", false ],
    "repeated preamble" => [ "/usr/bin/tmux\n/usr/bin/tmux\n#{table}", false ],
    "missing table" => [ "/usr/bin/tmux\n", false ],
    "malformed table" => [ "/usr/bin/tmux\n#{table}unexpected\n", false ]
  }.each do |description, (output, valid)|
    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-009
    it "validates #{description} without ignoring arbitrary output" do
      script = File.expand_path("../../../bin/lib/dev_supervisor.sh", __dir__)
      _, status = Open3.capture2e("bash", "-c", 'source "$1"; dev_supervisor_overmind_status_well_formed "$2"', "status-test", script, output)
      expect(status.success?).to be(valid)
    end
  end

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-009
  it "retains discovery failure diagnostics before requesting admission" do
    script = File.expand_path("../../../bin/lib/dev_worker_admission.sh", __dir__)
    command = <<~BASH
      source "$1"
      worker_admission_discover() { printf '%s' '{"status":"deferred","reason":"unknown supervisor status format"}'; return 1; }
      worker_admission_begin "#{'a' * 40}"
    BASH
    output, status = Open3.capture2e("bash", "-c", command, "status-test", script)
    expect(status.success?).to be(false)
    expect(output).to include("Worker discovery failed:", "unknown supervisor status format")
  end
end
