# frozen_string_literal: true

require_relative "../../../scripts/lib/rspec_impact"

module MainCi
  module ExecutionScope
    MARKER = /\AVerified test scope (full|selected) base ([0-9a-f]{40}) integration ([0-9a-f]{40})\z/
    CI_PATH = ".github/workflows/ci.yml"
    module_function

    # @spec MAIN-CI-009
    def read(project:, number:, head_sha:, client:, context: nil)
      repo = project.full_name
      context ||= client.pull_request_ci_context(repo, number)
      return unless valid_context?(context, head_sha:)

      policy = current_policy(client, repo, context.fetch(:default_sha))
      return unless policy.is_a?(Hash) && %w[shadow selective disabled].include?(policy["mode"])

      runs = client.full_verification_runs(repo, sha: head_sha, branch: context.fetch(:default_branch), event: "pull_request")
      run = runs.select { |row| row[:path] == CI_PATH && row[:event] == "pull_request" && row[:head_sha] == head_sha }.max_by { |row| row.fetch(:id) }
      legacy = { scope: "full" } unless policy["mode"] == "selective"
      return legacy unless run
      return unless run[:status] == "completed" && run[:conclusion] == "success"

      marker = verified_marker(client, repo, run)
      return legacy if marker == :missing
      return unless marker

      match = MARKER.match(marker)
      return unless match && (match[1] == "full" || policy["mode"] == "selective")

      selected = match[1] == "selected"
      required = policy["required_workflows"]
      if selected
        return unless required.is_a?(Hash) && required[CI_PATH].is_a?(Array) && required[CI_PATH].include?("test")
        system_jobs = required[".github/workflows/system_tests.yml"]
        return unless system_jobs.is_a?(Array) && system_jobs.include?("system")
      end
      { scope: match[1], base_sha: match[2], integration_sha: match[3], context: context,
        required_workflows: selected ? required.keys : [], manual_policy: selected ? manual_policy(policy) : nil }
    rescue GithubClient::Error, JSON::ParserError, KeyError, TypeError, ArgumentError
      nil
    end

    # @spec MAIN-CI-012
    def manual_policy(policy)
      acceptance = policy["selective_acceptance"]
      return unless acceptance.is_a?(Hash) && acceptance["manual_auto_merge"] == true

      Paid::RspecImpact::Policy.new(policy)
    rescue Paid::RspecImpact::Unavailable
      nil
    end

    # @spec MAIN-CI-012
    def full_push_verified?(client, repo, run, required_jobs)
      jobs = attempt_jobs(client, repo, run)
      verified = required_jobs.index_with { |name| successful_job(jobs, run, name) }
      return false if verified.value?(nil)
      return true unless run[:path] == CI_PATH

      marker(verified.fetch("test")) == "Verified test scope full base  integration #{run.fetch(:head_sha)}"
    end

    def verified_marker(client, repo, run)
      jobs = attempt_jobs(client, repo, run)
      return :missing unless jobs.any? { |job| job[:name] == "test" }

      test = successful_job(jobs, run, "test")
      marker(test) if test
    end

    def attempt_jobs(client, repo, run)
      client.workflow_attempt_jobs(repo, run_id: run.fetch(:id), attempt: run.fetch(:run_attempt))
    end

    def successful_job(jobs, run, name)
      matches = jobs.select { |job| job[:name] == name }
      return unless matches.one?

      job = matches.first
      return unless job[:status] == "completed" && job[:conclusion] == "success" &&
        job[:run_id] == run[:id] && job[:head_sha] == run[:head_sha] && job[:id].is_a?(Integer) && job[:id].positive?

      job
    end

    def marker(job)
      markers = job.fetch(:steps).select { |step| step[:name].to_s.start_with?("Verified test scope ") }
      return :missing if markers.empty?
      return unless markers.one? && markers.first[:status] == "completed" && markers.first[:conclusion] == "success"

      markers.first.fetch(:name)
    end

    def valid_context?(context, head_sha:)
      context.is_a?(Hash) && context[:head] == head_sha &&
        %i[head base default_sha].all? { |key| context[key].is_a?(String) && context[key].match?(/\A[0-9a-f]{40}\z/) } &&
        %i[base_ref default_branch].all? { |key| context[key].is_a?(String) && !context[key].empty? }
    end

    def current_policy(client, repo, sha)
      bytes = client.file_content(repo, path: ".github/test-impact-policy.json", ref: sha)
      return unless bytes.is_a?(String) && bytes.bytesize.between?(1, 65_536)

      JSON.parse(bytes)
    rescue GithubClient::NotFoundError
      { "mode" => "disabled" }
    end
  end
end
