# frozen_string_literal: true

module Inbox
  # Classifies a manual-review hold from durable producer evidence. The reason
  # is presentation context, not an authority to select a recovery path.
  # @spec OPERATOR-INBOX-002L
  class ManualReviewRecovery
    ENHANCEMENT_STOP_REASONS = [
      "Paid could not validate the enhancement agent's structured output.",
      "Paid reached the configured enhancement-round limit.",
      "Paid reached the configured limit of enhancement re-evaluation rounds.",
      "Round limit reached.",
      "Structured output failed validation.",
      "Paid could not complete the enhancement run because its provider connection was interrupted."
    ].freeze
    ENHANCEMENT_ROUND_LIMIT_REASON = /\APaid (?:has )?reached the configured limit of \d+ enhancement re-evaluation rounds for this issue\.\z/

    CREATE_PR_RELEASE_CONDITION = "Complete a recovery run and verify the current draft head before marking the pull request ready."
    CREATE_PR_REASON_PREFIX = "Draft PR #%<number>s stopped before review readiness:"
    RECOVERY_DEFAULTS = { dependency: nil, scanner_attempt: nil, pull_request: nil,
      agent_run: nil, active_run: nil, release_condition: nil }.freeze

    Recovery = Data.define(:kind, :dependency, :scanner_attempt, :pull_request, :agent_run, :active_run,
      :release_condition) do
      def enhancement? = kind == :enhancement
      def reopen_review? = kind == :reopen_review
      def dependency? = kind == :dependency
      def scanner? = kind == :scanner
      def create_pr? = kind == :create_pr
      def unknown? = kind == :unknown
      def current_run = active_run || agent_run
      def stop_reason
        AgentRun::ErrorMessageSanitizer.call(text: agent_run&.error_message).presence || "No stop reason was recorded."
      end

      # Only a scanner-confirmed recurrence (`verification_failed`) is an
      # operator decision to authorize new remediation; `verification_blocked`
      # stays with the automatic verifier (EAGER-QUEUE-013), which revisits it
      # on the next scan without a competing manually-triggered fix PR.
      def authorize_new_remediation? = scanner? && scanner_attempt&.status == "verification_failed"
    end

    def self.call(...) = new(...).call

    def self.create_pr_reason(number:, error:)
      reason = AgentRun::ErrorMessageSanitizer.call(text: error).presence || "The run stopped without a recorded reason."
      "#{format(CREATE_PR_REASON_PREFIX, number:)} #{reason}".truncate(500)
    end

    def self.create_pr_reason?(issue:, pull_request:)
      issue.agent_runs.where(project_id: pull_request.project_id, goal: "create_pr",
        pull_request_number: pull_request.github_number,
        status: AgentRun::TERMINAL_FAILURE_STATUSES + [ "retried" ]).any? do |producer|
        issue.manual_review_reason == create_pr_reason(number: pull_request.github_number, error: producer.error_message)
      end
    end

    def initialize(issue:)
      @issue = issue
    end

    def call
      return recovery(kind: :reopen_review) if issue.reopen_review_pending?
      return recovery(kind: :dependency, dependency: blocking_dependency) if blocking_dependency
      return recovery(kind: :scanner, scanner_attempt:) if scanner_recurrence?
      return recovery(kind: :enhancement) if enhancement_hold?
      return create_pr_recovery if failed_create_pr_run && draft_pull_request

      recovery(kind: :unknown)
    end

    private

    attr_reader :issue

    def recovery(kind:, **attributes)
      Recovery.new(**RECOVERY_DEFAULTS.merge(kind:, **attributes))
    end

    def create_pr_recovery
      recovery(kind: :create_pr, pull_request: draft_pull_request, agent_run: failed_create_pr_run,
        active_run: active_replacement_run, release_condition: CREATE_PR_RELEASE_CONDITION)
    end

    def draft_pull_request
      return @draft_pull_request if defined?(@draft_pull_request)
      return @draft_pull_request = nil unless failed_create_pr_run

      @draft_pull_request = issue.project.issues.find_by(
        is_pull_request: true, github_state: "open", pr_review_phase: Issue::DRAFT_PHASES,
        github_number: failed_create_pr_run.pull_request_number
      )
    end

    def failed_create_pr_run
      return @failed_create_pr_run if defined?(@failed_create_pr_run)

      @failed_create_pr_run = latest_failed_create_pr_run
    end

    def latest_failed_create_pr_run
      draft_numbers = issue.project.issues
        .where(is_pull_request: true, github_state: "open", pr_review_phase: Issue::DRAFT_PHASES)
        .select(:github_number)
      issue.agent_runs
        .where(goal: "create_pr", pull_request_number: draft_numbers,
          status: AgentRun::TERMINAL_FAILURE_STATUSES + [ "retried" ])
        .order(completed_at: :desc, id: :desc)
        .first
    end

    def active_replacement_run
      return @active_replacement_run if defined?(@active_replacement_run)
      return @active_replacement_run = nil unless failed_create_pr_run

      @active_replacement_run = issue.agent_runs
        .where(goal: "create_pr", status: AgentRun::UNFINISHED_STATUSES)
        .where("agent_runs.id > ?", failed_create_pr_run.id)
        .order(id: :desc)
        .first
    end

    def blocking_dependency
      issue.blocking_issues.first || deployment_dependency_issue || issue.blocking_external_dependencies.first
    end

    def deployment_dependency_issue
      issue.blocking_deployment_dependencies.first&.depends_on_issue
    end

    def scanner_recurrence?
      scanner_attempt&.status.in?(%w[verification_failed verification_blocked])
    end

    def scanner_attempt
      @scanner_attempt ||= issue.code_scanning_remediation_attempts.latest_per_issue.first
    end

    def enhancement_hold?
      question_driven_hold? ||
        legacy_enhancement_stop?
    end

    # Questions are stored on the issue and outlive a manual-review episode.
    # They identify the current producer only when that producer supplied no
    # reason; a nonblank reason must match the durable legacy enhancement set.
    def question_driven_hold?
      issue.manual_review_reason.blank? && issue.needs_input_questions.present?
    end

    # Old stops predate a machine-readable producer field. These are the stable
    # messages and bounded dynamic template emitted by the enhancement stop
    # paths, retained as compatibility provenance rather than treating arbitrary
    # prose as intent.
    def legacy_enhancement_stop?
      reason = issue.manual_review_reason.to_s
      reason.in?(ENHANCEMENT_STOP_REASONS) || reason.match?(ENHANCEMENT_ROUND_LIMIT_REASON)
    end
  end
end
