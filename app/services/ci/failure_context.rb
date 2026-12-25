# frozen_string_literal: true

module Ci
  # Builds the bounded failure context a CI repair prompt reasons about.
  # @spec CI-DIAGNOSIS-002 CI-DIAGNOSIS-003 CI-DIAGNOSIS-004
  class FailureContext
    GREEN_CONCLUSIONS = %w[success skipped neutral].freeze
    DEFAULT_MAX_CHARS = LogExtractor::DEFAULT_MAX_CHARS
    DEFAULT_MAX_WORKFLOW_CHARS = 6_000
    WORKFLOW_SECTION_SEPARATOR = "\n\n"
    WORKFLOW_TRUNCATION_MARKER = "# ... [truncated]"

    # A signal needs an unambiguous marker of its type. Wording such as "timed
    # out or failed" also appears in retry warnings and echoed commands, so it
    # never establishes a timeout.
    FAILURE_TYPE_PATTERNS = {
      database: /NoDatabaseError|database.*does not exist|PG::ConnectionBad|Mysql2::Error::ConnectionError/i,
      environment: /command not found|unknown command|no such file or directory.*config/i,
      dependency: /Gem::(LoadError|MissingSpecError|RequirementNotMetError)|LoadError.*cannot load|npm ERR!.*ENOENT|ModuleNotFoundError/i,
      service: /Connection refused|ECONNREFUSED|service.*unavailable|could not connect/i,
      timeout: /Timeout::Error|Net::(Read|Open)Timeout|execution expired|deadline exceeded|ETIMEDOUT|timed out after|exceeded the maximum execution time/i
    }.freeze

    attr_reader :checks, :output, :failure_types, :workflow_content

    def self.call(...)
      new(...).build
    end

    def initialize(repo:, checks:, github_client:, max_chars: DEFAULT_MAX_CHARS, ref: nil)
      @repo = repo
      @checks = Array(checks)
      @github_client = github_client
      @max_chars = max_chars
      @ref = ref
      @output = ""
      @failure_types = []
      @workflow_content = ""
    end

    def build
      @checks = failed_checks
      @output = extracted_output
      @failure_types = classify_failure_types
      @workflow_content = fetch_workflow_content
      self
    end

    def failing?
      checks.any?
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

      checks.each do |check|
        extracted = extract_check_output(check, remaining)
        next if extracted.blank?

        section = "## #{check[:name]}\n\n#{extracted.strip}"
        sections << section
        remaining = max_chars - sections.join("\n\n").length
        break unless remaining.positive?
      end

      sections.join("\n\n")
    end

    # The reported check output and the job log are reduced separately: the
    # reported failure is GitHub's own account of the check and stays intact,
    # while the log is reduced to bounded failure evidence.
    def extract_check_output(check, remaining)
      reported = reported_output(check, remaining)
      log = check_log(check)
      return "" if reported.blank? && log.blank?

      evidence = log_evidence(log, remaining - reported.length)
      [ reported, evidence ].reject(&:blank?).join("\n\n")
    end

    def reported_output(check, budget)
      return "" if budget <= 0

      text = redact(check[:output_text].to_s).strip
      return "" if text.blank?

      return text if text.length <= budget

      "#{text[0, budget]}\n#{LogExtractor::TRUNCATION_MARKER}"
    end

    def log_evidence(log, budget)
      return "" if log.blank? || budget <= 0

      LogExtractor.call(redact(log), max_chars: budget)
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
      run&.path&.split("@", 2)&.first
    rescue GithubClient::Error
      nil
    end

    # One aggregate budget covers everything the rendered excerpt contains:
    # headings, fences, separators and truncation markers.
    def fetch_and_combine_workflow_files(paths)
      sections = []
      remaining = DEFAULT_MAX_WORKFLOW_CHARS

      paths.each do |path|
        content = github_client.file_content(repo, path: path, ref: ref)
        next if content.blank?

        section = workflow_section(path, content, remaining)
        break if section.blank?

        sections << section
        remaining -= section.length + WORKFLOW_SECTION_SEPARATOR.length
        break unless remaining.positive?
      end

      sections.join(WORKFLOW_SECTION_SEPARATOR)
    end

    def workflow_section(path, content, remaining)
      heading = "### #{path}\n\n```yaml\n"
      closing = "\n```"
      body = redact(content).strip
      return "" if body.blank?

      body_budget = remaining - heading.length - closing.length
      return "" if body_budget <= 0

      marker = "\n#{WORKFLOW_TRUNCATION_MARKER}"
      if body.length > body_budget
        kept = body_budget - marker.length
        return "" if kept <= 0

        body = "#{body[0, kept]}#{marker}"
      end

      "#{heading}#{body}#{closing}"
    end

    def redact(text)
      normalized = text.to_s.encode("UTF-8", invalid: :replace, undef: :replace, replace: "")
      Knowledge::Redaction::Redactor.call(text: normalized).clean_text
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
