# frozen_string_literal: true

module Paid
  module RspecImpact
    # GitHub is the external evidence boundary; artifact claims are never proof.
    class Verification
      def initialize(client:, policy:, repo:, branch:)
        @client, @policy, @repo, @branch = client, policy, repo, branch
      end

      # @spec TEST-SUITE-032
      def call(sha)
        candidates = @client.runs(sha)
        @policy.workflows.map do |path, required_jobs|
          run = candidates.select { |item| item["path"] == path && item["head_sha"] == sha &&
            item["event"] == "push" && item["head_branch"] == @branch }
            .max_by { |item| [ item.fetch("id"), item.fetch("run_attempt") ] }
          valid = run && run["repository"].is_a?(Hash) && run["repository"]["full_name"].to_s.casecmp?(@repo) &&
            run["event"] == "push" && run["head_branch"] == @branch &&
            run["status"] == "completed" && run["conclusion"] == "success"
          RspecImpact.check(valid, "full_workflow_unverified")
          jobs = @client.jobs(run)
          required_jobs.each do |name|
            matching = jobs.select { |job| job["name"] == name }
            RspecImpact.check(matching.one? && matching.first["status"] == "completed" && matching.first["conclusion"] == "success", "full_job_unverified")
          end
          run.slice("id", "run_attempt", "head_sha", "path", "event", "head_branch", "conclusion")
        end
      end
    end
  end
end
