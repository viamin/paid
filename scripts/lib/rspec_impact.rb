# frozen_string_literal: true

require "json"
require "digest"
require "fileutils"
require "open3"
require "pathname"
require "time"
require_relative "rspec_shards"

module Paid
  module RspecImpact
    CORE_IMPLEMENTATION_SHA256 = Digest::SHA256.file(__FILE__).hexdigest.freeze
    LIMIT = 64 * 1024 * 1024
    POLICY_PATH = ".github/test-impact-policy.json"
    PUBLISHER = ".github/workflows/test-impact-baseline.yml"
    SHARDS = 5
    class Unavailable < StandardError; end

    module_function

    def check(condition, reason)
      raise Unavailable, reason unless condition
    end

    def read_bytes(path)
      check(File.file?(path) && !File.symlink?(path) && File.size(path).between?(1, LIMIT), "invalid_json_file")
      bytes = File.binread(path, LIMIT + 1)
      check(bytes.bytesize <= LIMIT, "invalid_json_file")
      bytes
    end

    def read_json(path, digest: nil)
      bytes = read_bytes(path)
      check(digest.nil? || (digest.is_a?(String) && digest.match?(/\A[0-9a-f]{64}\z/) && Digest::SHA256.hexdigest(bytes) == digest), "plan_digest_mismatch")
      JSON.parse(bytes)
    end

    def write_json(path, value)
      FileUtils.mkdir_p(File.dirname(path))
      temporary = "#{path}.#{Process.pid}.tmp"
      File.write(temporary, JSON.pretty_generate(value) + "\n")
      File.rename(temporary, path)
    ensure
      FileUtils.rm_f(temporary) if temporary
    end

    def revision(value)
      check(value.is_a?(String) && value.match?(/\A[0-9a-f]{40}\z/), "invalid_revision")
      value
    end

    def disabled? = ENV["PAID_TIA_DISABLED"] == "true" || ENV["RSPEC_IMPACT_DISABLED"] == "1"

    def git(root, *arguments)
      output, _error, status = Open3.capture3("git", "-C", root, *arguments)
      check(status.success?, "history_unavailable")
      output
    end

    # @spec TEST-SUITE-055 TEST-SUITE-056
    def ancestor?(root, ancestor, descendant)
      _output, _error, status = Open3.capture3("git", "-C", root, "merge-base", "--is-ancestor", revision(ancestor), revision(descendant))
      check([ 0, 1 ].include?(status.exitstatus), "history_unavailable")
      status.success?
    end

    def inventory(root, sha)
      git(root, "ls-tree", "-r", "--name-only", "-z", revision(sha), "--", "spec/")
        .split("\0").select { |path| RspecShards.eligible?(path) }.sort
    end

    def recipe(root, sha)
      inputs = %w[Gemfile.lock .tool-versions .rspec .github/workflows/ci.yml
        spec/spec_helper.rb spec/rails_helper.rb spec/support/spec_coverage_decision.rb
        bin/rspec-shard bin/rspec-impact bin/prepare-test-bundle scripts/lib/rspec_shards.rb scripts/lib/rspec_impact.rb]
      inputs += git(root, "ls-tree", "-r", "--name-only", "-z", revision(sha), "--", "scripts/lib/rspec_impact").split("\0")
      inputs.concat([ POLICY_PATH, PUBLISHER ])
      digest = Digest::SHA256.new
      inputs.sort.each { |path| digest << path << "\0" << git(root, "show", "#{sha}:#{path}") << "\0" }
      digest.hexdigest
    end

    # @spec TEST-SUITE-037
    def report(plan, reports, expected_count: SHARDS)
      examples = reports.flat_map { |data| data.fetch("examples") }
      files = examples.map { |example| example_spec_file(example) }
      scope = plan.fetch("scope").to_h { |file| [ file, true ] }
      complete = reports.size == expected_count && reports.all? do |data|
        summary = data.fetch("summary")
        rows = data.fetch("examples")
        summary["example_count"] == rows.size && summary["failure_count"] == rows.count { |row| row["status"] == "failed" } &&
          summary["errors_outside_of_examples_count"] == 0
      end
      complete &&= files.all? { |file| scope.key?(file) }
      failures = examples.zip(files).filter_map { |example, file| file if example.fetch("status") == "failed" }.uniq.sort
      misses = failures - plan.fetch("spec_files")
      plan.merge("failure_evidence" => complete ? "observed" : "unknown",
        "observed_failing_files" => failures,
        "missed_failing_file_fraction" => complete && failures.any? ? misses.size.fdiv(failures.size) : nil,
        "missed_failing_files" => misses,
        "full_rspec_seconds" => reports.sum { |data| data.fetch("summary").fetch("duration") },
        "full_verification_required" => true)
    end

    def example_spec_file(example)
      id = example["id"]
      id.delete_prefix("./")[/\A(spec\/.+_spec\.rb)\[(?:[1-9]\d*:)*[1-9]\d*\]\z/, 1] if id.is_a?(String)
    end

    class Policy
      attr_reader :data

      def initialize(data)
        @data = data
        RspecImpact.check(data.is_a?(Hash) && %w[shadow selective disabled].include?(data["mode"]), "invalid_policy")
        age = data["max_age_seconds"]
        workflows = data["required_workflows"]
        RspecImpact.check(age.is_a?(Integer) && age.between?(1, 604_800), "invalid_policy")
        RspecImpact.check(workflows.is_a?(Hash) && !workflows.empty? && workflows.all? do |path, jobs|
          path.match?(%r{\A\.github/workflows/[a-zA-Z0-9_-]+\.ya?ml\z}) && jobs.is_a?(Array) && !jobs.empty? && jobs.all? { |job| job.is_a?(String) && !job.empty? }
        end, "invalid_policy")
        RspecImpact.check(workflows.fetch(".github/workflows/ci.yml", []).include?("test") &&
          workflows.fetch(".github/workflows/system_tests.yml", []).include?("system"), "invalid_policy")
        RspecImpact.check(data["always_run"].is_a?(Array) && data["always_run"].all? { |path| path.is_a?(String) && path.start_with?("spec/") && !path.include?("..") }, "invalid_policy")
        RspecImpact.check(selective_acceptance?, "invalid_policy") if selective?
      end

      def enabled? = data.fetch("mode") != "disabled"
      def selective? = data.fetch("mode") == "selective"
      def full_verification_required? = true
      def age = data.fetch("max_age_seconds")
      def workflows = data.fetch("required_workflows")

      # @spec TEST-SUITE-035 TEST-SUITE-057 TEST-SUITE-060
      def conservative?(paths, known_inputs: [])
        paths.any? { |path| !(RspecShards.eligible?(path) || mapped_input?(path) || known_inputs.include?(path)) }
      end

      # Inputs whose per-example execution project-call collection records.
      def mapped_input?(path)
        (path.end_with?(".rb") && path.start_with?("app/", "lib/", "spec/support/")) ||
          (path.end_with?(".erb") && path.start_with?("app/"))
      end

      def always_run(scope)
        scope.select { |path| data.fetch("always_run").any? { |pattern| File.fnmatch?(pattern, path, File::FNM_PATHNAME) } }
      end

      private

      def selective_acceptance?
        acceptance = data["selective_acceptance"]
        data["source_inspection_audit_complete"] == true && acceptance.is_a?(Hash) && acceptance["decision"] == "go" &&
          acceptance["recovery_mode"] == "manual" && acceptance["evidence"].is_a?(String) &&
          acceptance["evidence"].match?(%r{\Adocs/(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_-]+\.md\z}) &&
          %w[shadow_revision recovery_revision].all? do |key|
            acceptance[key].is_a?(String) && acceptance[key].match?(/\A[0-9a-f]{40}\z/)
          end
      end
    end
  end
end

require_relative "rspec_impact/verification"
