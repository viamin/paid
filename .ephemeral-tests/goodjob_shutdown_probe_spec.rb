# frozen_string_literal: true

require "spec_helper"
require "open3"
require "json"

RSpec.describe "Isolated GoodJob maintenance shutdown" do # rubocop:disable RSpec/DescribeClass
  it "does not mistake retained interrupted history for a live execution" do
    output, status = Open3.capture2e("ruby", File.join(__dir__, "goodjob_shutdown_probe.rb"), "300")
    puts output
    expect(status.success?).to be(true), output
    before = JSON.parse(output.lines.find { |line| line.start_with?("goodjob_shutdown_probe:") }.delete_prefix("goodjob_shutdown_probe:"))
    after_output, after_status = Open3.capture2e("ruby", File.join(__dir__, "goodjob_shutdown_after_exit.rb"), before.fetch("job_id"))
    puts after_output
    expect(after_status.success?).to be(true), after_output
    after = JSON.parse(after_output.lines.find { |line| line.start_with?("goodjob_shutdown_after_exit:") }.delete_prefix("goodjob_shutdown_after_exit:"))
    expect(after).to include("native_running" => false, "claim_recorded" => false, "executing_jobs" => 0)
  end
end
