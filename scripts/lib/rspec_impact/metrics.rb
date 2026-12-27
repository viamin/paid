# frozen_string_literal: true

require_relative "execution"

module Paid
  module RspecImpact
    module_function

    # GitHub job/step time is observed elapsed time, not CPU or billed time.
    # @spec TEST-SUITE-059
    def shard_metrics(jobs:, count:, context:, plan:)
      check(count.is_a?(Integer) && count.between?(1, SHARDS) && jobs.is_a?(Array), "timings_unavailable")
      check(plan.is_a?(Hash) && plan["scope"].is_a?(Array) && plan["spec_files"].is_a?(Array) &&
        plan["context"].is_a?(Hash) && context.all? { |key, value| plan["context"][key] == value }, "timings_unavailable")
      normal = jobs.select { |job| job["name"].to_s.match?(/\Atest-shard \(\d+\)\z/) }
      expected = count.times.map { |index| "test-shard (#{index})" }
      names = normal.map { |job| job["name"] }
      check(names.uniq == names && (names - expected).empty?, "timings_incomplete")
      missing = expected - names
      recovery = jobs.select { |job| job["name"] == "Recover dropped test shards" && job["status"] == "completed" }
      check(missing.empty? || recovery.one?, "timings_incomplete")
      measured = normal + recovery
      check(measured.all? { |job| job["run_id"].to_s == context["run_id"] && job["run_attempt"].to_s == context["attempt"] &&
        job["head_sha"] == (context["pr_head_sha"] || context["candidate_sha"]) }, "timings_context_mismatch")
      rows = measured.map { |job| shard_job_metrics(job) }
      { "status" => "observed", "context" => context, "scope" => plan["execution_scope"], "shard_count" => count,
        "selected_spec_count" => plan.fetch("spec_files").size, "total_spec_count" => plan.fetch("scope").size,
        "missing_normal_jobs" => missing,
        "runner_seconds" => rows.sum { |row| row.fetch("elapsed_seconds") },
        "shard_wall_seconds" => (measured.map { |job| Time.iso8601(job.fetch("completed_at")) }.max -
          measured.map { |job| Time.iso8601(job.fetch("started_at")) }.min), "jobs" => rows }
    rescue KeyError, ArgumentError, TypeError
      raise Unavailable, "timings_unavailable"
    end

    def shard_job_metrics(job)
      check(job["status"] == "completed", "timings_incomplete")
      started = Time.iso8601(job.fetch("started_at"))
      finished = Time.iso8601(job.fetch("completed_at"))
      check(finished >= started, "timings_unavailable")
      step = Array(job["steps"]).find { |item| [ "Run tests", "Run recovered shards" ].include?(item["name"]) }
      setup = duration = nil
      if step && step["started_at"] && step["completed_at"]
        from = Time.iso8601(step.fetch("started_at"))
        to = Time.iso8601(step.fetch("completed_at"))
        check(from >= started && to >= from && to <= finished, "timings_unavailable")
        setup = from - started
        duration = to - from
      end
      { "name" => job["name"], "conclusion" => job["conclusion"], "elapsed_seconds" => finished - started,
        "setup_seconds" => setup, "test_step_seconds" => duration }
    end
  end
end
