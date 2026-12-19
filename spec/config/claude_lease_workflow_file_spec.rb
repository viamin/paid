# frozen_string_literal: true

require "spec_helper"
require "pathname"
require "psych"

class ClaudeLeaseWorkflowFile < Pathname
end

RSpec.describe ClaudeLeaseWorkflowFile, :no_db do
  let(:root) { Pathname.new(File.expand_path("../..", __dir__)) }

  {
    ".github/workflows/ci.yml" => %w[test-shards shard-recovery],
    ".github/workflows/test_prof.yml" => %w[profile]
  }.each do |path, jobs|
    jobs.each do |job_name|
      # @spec SUBSCRIPTION-RUNNER-AUTH-019
      it "provides real Redis for #{path} #{job_name} lease integration tests" do
        job = Psych.safe_load_file(root.join(path), aliases: true).fetch("jobs").fetch(job_name)
        redis = job.fetch("services").fetch("redis", {})

        expect(redis).to include("image" => "redis:7-alpine", "ports" => [ "6379:6379" ])
        expect(redis.fetch("options", "")).to include("--health-cmd=\"redis-cli ping\"")
        expect(job.fetch("env")).to include("REDIS_URL" => "redis://localhost:6379/15")
      end
    end
  end
end
