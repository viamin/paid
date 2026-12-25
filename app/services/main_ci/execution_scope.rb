# frozen_string_literal: true

module MainCi
  module ExecutionScope
    MARKER = /\AVerified test scope (full|selected) base ([0-9a-f]{40}) integration ([0-9a-f]{40})\z/
    module_function

    # @spec MAIN-CI-009
    def read(project:, number:, head_sha:, client:, context: nil)
      repo = project.full_name
      context ||= client.pull_request_ci_context(repo, number)
      return unless valid_context?(context, head_sha:)

      policy = current_policy(client, repo, context.fetch(:default_sha))
      return unless policy.is_a?(Hash) && %w[shadow selective disabled].include?(policy["mode"])

      runs = client.full_verification_runs(repo, sha: head_sha, branch: context.fetch(:default_branch), event: "pull_request")
      run = runs.select { |row| row[:path] == ".github/workflows/ci.yml" && row[:event] == "pull_request" && row[:head_sha] == head_sha }.max_by { |row| row.fetch(:id) }
      legacy = { scope: "full" } unless policy["mode"] == "selective"
      return legacy unless run
      return unless run[:status] == "completed" && run[:conclusion] == "success"

      jobs = client.workflow_attempt_jobs(repo, run_id: run.fetch(:id), attempt: run.fetch(:run_attempt))
      tests = jobs.select { |job| job[:name] == "test" }
      return legacy if tests.empty?
      return unless tests.one? && tests.first[:status] == "completed" && tests.first[:conclusion] == "success" &&
        tests.first[:run_id] == run[:id] && tests.first[:head_sha] == head_sha && tests.first[:id].is_a?(Integer) && tests.first[:id].positive?

      markers = tests.first.fetch(:steps).select { |step| step[:name].to_s.start_with?("Verified test scope ") }
      return legacy if markers.empty?
      return unless markers.one? && markers.first[:status] == "completed" && markers.first[:conclusion] == "success"

      match = MARKER.match(markers.first.fetch(:name))
      return unless match && (match[1] == "full" || policy["mode"] == "selective")

      selected = match[1] == "selected"
      required = policy["required_workflows"]
      if selected
        return unless required.is_a?(Hash) && %w[.github/workflows/ci.yml .github/workflows/system_tests.yml].all? { |path| required.key?(path) }
      end
      { scope: match[1], base_sha: match[2], integration_sha: match[3], context: context,
        required_workflows: selected ? required.keys : [] }
    rescue GithubClient::Error, JSON::ParserError, KeyError, TypeError, ArgumentError
      nil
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
