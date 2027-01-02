# frozen_string_literal: true

module Ci
  class FailureContext
    GREEN_CONCLUSIONS = %w[success skipped neutral].freeze
    DEFAULT_MAX_CHARS = LogExtractor::DEFAULT_MAX_CHARS
    DEFAULT_MAX_WORKFLOW_CHARS = 6_000
    MAX_WORKFLOW_FILES = 3

    FAILURE_TYPE_PATTERNS = {
      database: /NoDatabaseError|database.*does not exist|PG::ConnectionBad|Mysql2::Error::ConnectionError/i,
      environment: /command not found|unknown command|no such file or directory.*config/i,
      dependency: /Gem::(LoadError|MissingSpecError|RequirementNotMetError)|LoadError.*cannot load|npm ERR!.*ENOENT|ModuleNotFoundError/i,
      service: /Connection refused|ECONNREFUSED|service.*unavailable|could not connect/i,
      timeout: /Timeout::Error|timed?\s*out|deadline exceeded|Net::ReadTimeout/i
    }.freeze

    # A check that never started, left no evidence, or failed on a missing
    # dependency or unreachable service has not established a repository defect.
    SETUP_FAILURE_CONCLUSIONS = %w[startup_failure].freeze
    SETUP_FAILURE_TYPES = %i[database dependency environment service].freeze

    attr_reader :checks, :output, :failure_types, :workflow_content, :workflow_files

    def self.call(...)
      new(...).build
    end

    def initialize(repo:, checks:, github_client:, max_chars: DEFAULT_MAX_CHARS, ref: nil, include_workflow: true)
      @repo = repo
      @checks = Array(checks)
      @github_client = github_client
      @max_chars = max_chars
      @ref = ref
      @include_workflow = include_workflow
      @output = ""
      @failure_types = []
      @workflow_content = ""
      @workflow_files = []
      @run_attempts = {}
    end

    def build
      @checks = failed_checks
      @output = extracted_output
      @failure_types = classify_failure_types
      @workflow_content = fetch_workflow_content if @include_workflow
      self
    end

    def failing?
      checks.any?
    end

    # Whether the observed failure can be read as a setup failure rather than a
    # proven repository defect. A missing log is incomplete evidence, so it
    # never rules the repository out. When one failed check has ordinary output
    # but another has none, the check without evidence keeps the
    # repository-vs-environment diagnosis open.
    # @spec AUTO-MERGE-026
    def setup_failure?
      return true if output.blank?
      return true if checks_with_missing_output.any?
      return true if checks.any? { |check| SETUP_FAILURE_CONCLUSIONS.include?(check[:conclusion].to_s) }

      failure_types.intersect?(SETUP_FAILURE_TYPES)
    end

    # The attempt number of the observed Actions run, when the run reported one.
    def run_attempt(run_id)
      @run_attempts[run_id.to_s]
    end

    # @spec FOCUSED-RUN-019
    # Match only a diagnostic in the bounded, redacted output already fetched for this prompt.
    def diagnostic_at(path:, line:)
      return unless path.is_a?(String) && path.present? && !path.match?(/[\r\n:]/)
      return unless line.is_a?(Integer) && line.positive?

      return if @single_check_output.blank? || @single_check_output.end_with?("... [truncated]")

      prefix = "#{path}:#{line}:"
      matches = @single_check_output.lines.filter_map do |entry|
        text = entry.sub(/\A\d{4}-\d\d-\d\dT[\d:.]+Z\s+/, "").strip
        text if text.match?(/\A[^:]+:\d+:(?:\d+:?)?\s+error\b/i)
      end
      matches.uniq!
      matches.first if matches.one? && matches.first.start_with?(prefix)
    end

    private

    attr_reader :repo, :github_client, :max_chars, :ref

    def failed_checks
      checks.select do |check|
        conclusion = check[:conclusion].to_s
        conclusion.present? && !GREEN_CONCLUSIONS.include?(conclusion)
      end
    end

    def extracted_output
      remaining = max_chars
      sections = []
      @single_check_output = nil
      @checks_with_missing_output = []

      checks.each do |check|
        raw = raw_check_output(check)
        if raw.blank?
          @checks_with_missing_output << check
          next
        end

        next unless remaining.positive?

        extracted = LogExtractor.call(redact(raw), max_chars: remaining)
        if extracted.blank?
          @checks_with_missing_output << check
          next
        end

        @single_check_output = extracted if checks.one?
        section = "## #{check[:name]}\n\n#{extracted.strip}"
        sections << section
        remaining = max_chars - sections.join("\n\n").length
      end

      sections.join("\n\n")
    end

    def checks_with_missing_output
      @checks_with_missing_output ||= []
    end

    def classify_failure_types
      return [] if output.blank?

      FAILURE_TYPE_PATTERNS.filter_map do |type, pattern|
        type if output.match?(pattern)
      end
    end

    def fetch_workflow_content
      return "" if checks.empty?

      run_ids = checks.filter_map { |c| self.class.actions_run_id_from_url(c[:details_url]) }.uniq
      return "" if run_ids.empty?

      paths = run_ids.filter_map { |rid| workflow_path_for_run(rid) }.uniq
      return "" if paths.empty?

      fetch_and_combine_workflow_files(paths)
    rescue GithubClient::Error => e
      Rails.logger.warn(
        message: "ci.failure_context_workflow_fetch_failed",
        repo: repo,
        error_class: e.class.name
      )
      ""
    end

    def self.actions_run_id_from_url(url)
      url.to_s[%r{/actions/runs/(\d+)/}, 1]
    end

    def workflow_path_for_run(run_id)
      run = github_client.actions_run(repo, run_id)
      record_run_attempt(run_id, run)
      run&.path&.split("@", 2)&.first
    rescue GithubClient::Error
      nil
    end

    # The Checks API reports no attempt number, so the Actions run carries it.
    def record_run_attempt(run_id, run)
      attempt = run.run_attempt if run.respond_to?(:run_attempt)
      @run_attempts[run_id.to_s] = attempt if attempt.present?
    end

    # The whole workflow file is kept for command derivation; only the prompt
    # excerpt stays inside the workflow character budget.
    def fetch_and_combine_workflow_files(paths)
      remaining = DEFAULT_MAX_WORKFLOW_CHARS
      sections = []

      paths.first(MAX_WORKFLOW_FILES).each do |path|
        content = github_client.file_content(repo, path: path, ref: ref)
        next if content.blank?

        @workflow_files << { path:, content: }
        next if remaining <= 0

        section = "### #{path}\n\n```yaml\n#{content.strip}\n```"
        sections << section
        remaining -= section.length
      end

      sections.join("\n\n")
    end

    def redact(text)
      normalized = text.to_s.encode("UTF-8", invalid: :replace, undef: :replace, replace: "")
      Knowledge::Redaction::Redactor.call(text: normalized).clean_text
    end

    def raw_check_output(check)
      [
        check[:output_text],
        check_log(check)
      ].compact_blank.join("\n\n")
    end

    def check_log(check)
      github_client.check_run_log(repo, check)
    rescue GithubClient::Error => e
      Rails.logger.warn(
        message: "ci.failure_context_log_fetch_failed",
        repo: repo,
        check_name: check[:name],
        check_run_id: check[:id],
        error_class: e.class.name
      )
      nil
    end
  end
end
