# frozen_string_literal: true

require "spec_helper"
require "open3"
require "json"

RSpec.describe "Isolated GoodJob maintenance shutdown" do # rubocop:disable RSpec/DescribeClass
  it "does not mistake retained interrupted history for a live execution" do
    output, status = Open3.capture2e("ruby", File.join(__dir__, "goodjob_shutdown_probe.rb"), "300")
    File.write("tmp/test_prof/shutdown-child.log", output)
    puts output.lines.grep(/^goodjob_shutdown_probe:/)
    expect(status.success?).to be(true), output.lines.last(15).join
    before = JSON.parse(output.lines.find { |line| line.start_with?("goodjob_shutdown_probe:") }.delete_prefix("goodjob_shutdown_probe:"))
    after_output, after_status = Open3.capture2e("ruby", File.join(__dir__, "goodjob_shutdown_after_exit.rb"), before.fetch("job_id"))
    File.write("tmp/test_prof/shutdown-after-exit.log", after_output)
    puts after_output.lines.grep(/^goodjob_shutdown_(ownership|after_exit):/)
    expect(after_status.success?).to be(true), after_output.lines.last(30).join
    after = JSON.parse(after_output.lines.find { |line| line.start_with?("goodjob_shutdown_after_exit:") }.delete_prefix("goodjob_shutdown_after_exit:"))
    expect(after).to include("native_running" => false, "claim_recorded" => false, "executing_jobs" => 0)
  end
end
