# frozen_string_literal: true

require "spec_helper"
require "json"
require "open3"
require_relative "../app/services/prompts/goal_review_pull_request"

RSpec.describe Prompts::GoalReviewPullRequest, :no_db do
  # @spec REVIEW-PR-002
  it "recovers the complete shallow-clone diff and rejects moved live refs" do
    script = File.expand_path("verify_review_comparison.py", __dir__)
    stdout, stderr, status = Open3.capture3("python3", script)

    expect(status.success?).to be(true), "#{stdout}\n#{stderr}"
    expect(JSON.parse(stdout).fetch("status")).to eq("passed")
  end
end
