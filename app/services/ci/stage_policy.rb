# frozen_string_literal: true

require_relative "check_runs"

module Ci
  # Project-owned stage requirements; skipped draft gates are not merge evidence.
  # @spec STAGED-CI-001 STAGED-CI-004
  class StagePolicy
    def initialize(review_settings)
      @settings = review_settings.is_a?(Hash) ? review_settings.fetch("ci_stages", {}) : {}
    end

    def active?
      @settings != {}
    end

    def valid?
      return true unless active?
      return false unless @settings.is_a?(Hash) && (@settings.keys - %w[ready_checks deferred_checks]).empty?

      names_valid?(@settings["ready_checks"]) && @settings["ready_checks"].any? &&
        names_valid?(@settings.fetch("deferred_checks", []))
    end

    def deferred_names
      active? && valid? ? @settings["ready_checks"] + @settings.fetch("deferred_checks", []) : []
    end

    def deferred?(name)
      deferred_names.include?(name)
    end

    def ready?(checks:, head_sha:, workflow_runs: nil)
      return true unless active?
      return false unless valid? && head_sha.is_a?(String) && !head_sha.empty?

      @settings["ready_checks"].all? do |name|
        candidates = Array(checks).select { |item| item[:name] == name }
        candidates = candidates.select { |item| workflow_runs.any? { |run| run[:id] == item[:workflow_run_id] } } if workflow_runs
        check = candidates.max_by { |item| item[:id].to_i }
        check && check[:status] == "completed" && check[:conclusion] == "success" &&
          check[:head_sha] == head_sha && check[:app_slug] == "github-actions"
      end
    end

    # @spec STAGED-CI-003
    def self.for_merge(project)
      return new(project.review_settings) unless project.respond_to?(:new_record?) && !project.new_record?

      settings = project.class.uncached do
        project.class.where(id: project.id, owner: project.owner, repo: project.repo).pick(:review_settings)
      end
      # Missing or repointed rows cannot become an unconfigured policy.
      new(settings.is_a?(Hash) ? settings : { "ci_stages" => nil })
    end

    # @spec STAGED-CI-003
    def self.merge_ready?(project:, client:, pr_data:, checks: nil, workflow_runs: nil)
      policy = for_merge(project)
      return true unless policy.active?
      return false if pr_data.nil?

      draft = pr_data.respond_to?(:draft) ? pr_data.draft : pr_data[:draft]
      return false unless draft == false

      sha = if pr_data.respond_to?(:head_sha)
        pr_data.head_sha
      elsif pr_data.respond_to?(:head)
        pr_data.head&.sha
      else
        pr_data.dig(:head, :sha)
      end
      checks ||= client.check_runs_for_ref(project.full_name, sha)
      return false if checks.nil? || checks.empty?

      workflow_runs ||= client.workflow_runs_for_sha(project.full_name, sha)
      return false unless workflow_runs.any? && workflow_runs.all? do |run|
        run[:head_sha] == sha && run[:status] == "completed" && %w[success skipped neutral].include?(run[:conclusion]) &&
          run[:id].is_a?(Integer) && run[:id].positive? && run[:workflow_id].is_a?(Integer) && run[:workflow_id].positive?
      end

      current = CheckRuns.current(checks: checks, workflow_runs: workflow_runs, head_sha: sha)
      policy.ready?(checks: current, head_sha: sha, workflow_runs: workflow_runs)
    rescue GithubClient::Error
      false
    end

    private

    def names_valid?(names)
      names.is_a?(Array) && names.size <= 50 && names.uniq == names &&
        names.all? { |name| name.is_a?(String) && !name.strip.empty? && name == name.strip && name.size <= 200 }
    end
  end
end
