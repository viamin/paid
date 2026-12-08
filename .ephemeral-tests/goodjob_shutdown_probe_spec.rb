# frozen_string_literal: true

require "spec_helper"
require "open3"
require "json"

RSpec.describe "Isolated GoodJob maintenance shutdown" do # rubocop:disable RSpec/DescribeClass
  [ 0, 300 ].each do |duration|
    it "records native shutdown state for a #{duration}-second probe" do
      output, status = Open3.capture2e("ruby", File.join(__dir__, "goodjob_shutdown_probe.rb"), duration.to_s)
      puts output
      expect(status.success?).to be(true), output
      line = output.lines.find { |value| value.start_with?("goodjob_shutdown_probe:") }
      expect(line).not_to be_nil
      expect(JSON.parse(line.delete_prefix("goodjob_shutdown_probe:"))).to include("shutdown_complete" => true)
    end
  end
end
