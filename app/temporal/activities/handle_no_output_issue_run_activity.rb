# frozen_string_literal: true

require "digest"

module Activities
  # Handles issue-based agent runs that complete without producing a PR or commit.
  #
  # Classifies the outcome as either:
  # - `no_code_required`: the agent explicitly declared (via a marker in its
  #   output) that the issue's work is complete and no code change is needed
  #   — e.g. an umbrella/verification issue whose closeout scope is docs and
  #   follow-up filing. Distinct from `recommend_close` because it is an
  #   agent-asserted completion, not a Paid-side guess.
  # - `recommend_close`: agent performed real work (iterations/cost > 0) but
  #   produced no code changes (issue may be already satisfied, obsolete, or
  #   not actionable)
  # - `needs_input`: reserved for future classifications where there are
  #   concrete questions for a human to answer
  # - `provider_error`: provider returned an error (e.g. credit/quota exhaustion)
  #   before the agent actually ran. The run is failed so retry / provider
  #   fallback handles it instead of parking the issue.
  #
  # For each human-actionable outcome, posts a GitHub comment with
  # actionable next steps and updates the Paid-side issue state so users are not
  # left at a dead end.
  class HandleNoOutputIssueRunActivity < BaseActivity
    activity_name "HandleNoOutputIssueRun"

    CLASSIFICATION_LOG_LIMIT = 500
    PAID_NEEDS_INPUT_LABEL = "paid-needs-input"
    PAID_RECOMMEND_CLOSE_LABEL = "paid-recommend-close"
    NEEDS_INPUT_COMMENT_MARKER = "<!-- paid:needs-input -->"
    RECOMMEND_CLOSE_COMMENT_MARKER = "<!-- paid:recommend-close -->"
    NO_CODE_REQUIRED_COMMENT_MARKER = "<!-- paid:no-code-required-complete -->"
    ISSUE_EXPLANATION_COMMENT_FAILURE_KEY = "issue_explanation_comment_failure"

    # Agent-emitted declaration channel (parsed from the agent's own output,
    # never posted to GitHub verbatim). Mirrors the fenced-block
    # marker pattern used by ParseCrossRepoIssuePlanActivity.
    NO_CODE_REQUIRED_DECLARATION_PATTERN = /<!--\s*paid:no-code-required\s*-->/.freeze
    NO_CODE_REQUIRED_RATIONALE_PATTERN = /<!--\s*no-code-required-rationale-start\s*-->\n?(.*?)\n?<!--\s*no-code-required-rationale-end\s*-->/m.freeze

    SUPPLEMENTARY_ERROR_PATTERNS = [
      /quota exceeded/i,
      /rate.?limit/i,
      /too many requests/i,
      /\b429\b/,
      /free model usage limit reached/i,
      /requires more credits,? or fewer max_tokens/i,
      /can only afford \d+/i,
      %r{visit .*/credits .*add more credits}i,
      /add more credits/i,
      /not enough credits/i,
      /purchase (?:more )?credits/i,
      /buy (?:more )?credits/i,
      /requires? more credits/i
    ].freeze

    COMMENT_REDACTION_ONLY_PATTERNS = [
      /requires more credits/i,
      /add more credits/i,
      /not enough credits/i,
      /purchase (?:more )?credits/i,
      /buy (?:more )?credits/i,
      /requires? more credits/i
    ].freeze

    INFRASTRUCTURE_ERROR_PATTERNS = [
      /bwrap:.*namespace/i,
      /no permissions to create a new namespace/i,
      /non-privileged user namespaces/i,
      /cannot create namespace/i,
      /unshare failed/i,
      /bubblewrap.*(error|fail)/i,
      /container.*failed to start/i,
      /failed to create container/i,
      /sandbox.*error/i,
      /docker.*permission denied/i,
      /exec format error/i,
      # Agent CLI misconfiguration: the agent process started but its
      # configured model is not resolvable (e.g. opencode's
      # ProviderModelNotFoundError when the configured provider/model
      # pair is missing). The agent does no work, so this must not be
      # misclassified as recommend_close. The trailing colon in the
      # `Model not found:` pattern matches opencode's actual output
      # (`Error: Model not found: glm-5.1/.`) and avoids false-positives
      # on agents that simply quote that phrase from an issue body.
      /ProviderModelNotFoundError/,
      /Model not found:/i
    ].freeze

    TERMINAL_INFRASTRUCTURE_ERROR_PATTERNS = {
      "disk_full" => /no space left on device/i,
      "permission_rejected" => /permission requested: .*auto-rejecting/i
    }.freeze
    DIAGNOSTIC_EXCERPT_LIMIT = 2000
    DIAGNOSTIC_MATCH_LIMIT = 20

    class ExecutionChanged < StandardError; end
    class RunStateChanged < StandardError; end
    PERMISSION_REQUESTED_PATTERN = /permission requested:/i
    TOOL_PERMISSION_REJECTED_PATTERN = /the user rejected permission to use this specific tool call/i

    def execute(input) # @spec NO-OUTPUT-ISSUE-001 NO-OUTPUT-ISSUE-002 NO-OUTPUT-ISSUE-003 NO-OUTPUT-ISSUE-004 NO-OUTPUT-ISSUE-005 NO-OUTPUT-ISSUE-008 NO-OUTPUT-ISSUE-010 NO-OUTPUT-ISSUE-011 NO-OUTPUT-ISSUE-012
      agent_run_id = input[:agent_run_id]
      output_present = input.fetch(:output_present, false)

      agent_run = AgentRun.find(agent_run_id)
      issue = agent_run.issue

      unless issue
        return track_phase(agent_run_id: agent_run_id, phase_key: "handle_no_output_issue_run", phase_group: "post", agent_run: agent_run, metadata: { outcome: "no_issue" }) do
          mark_complete_without_issue(agent_run)
        end
      end

      project = agent_run.project
      client = project.client
      # Small window: quoted back to humans in the GitHub comment only.
      # Classification reads a wider recent-log window so it never turns on
      # where output landed.
      agent_summary = agent_run.agent_summary_with_stderr_fallback(limit: 100)
      evidence = classification_evidence_for(agent_run)
      no_code_required_rationale = parse_no_code_required_rationale(evidence.fetch(:output))
      outcome = classify_outcome(agent_run, output_present, evidence, no_code_required_rationale)
      outcome = revalidate_classification(agent_run, evidence, outcome)

      track_phase(agent_run_id: agent_run_id, phase_key: "handle_no_output_issue_run", phase_group: "post", agent_run: agent_run, metadata: { outcome: outcome }) do
        case outcome
        when "provider_error"
          handle_provider_error(client, agent_run, agent_summary)
        when "infrastructure_error"
          handle_infrastructure_error(client, agent_run, agent_summary)
        when "no_code_required"
          handle_no_code_required(client, agent_run, no_code_required_rationale)
          agent_run.complete!
          agent_run.log!("system", "Completed without PR: #{outcome}")
        when "needs_input"
          if terminal_failure_needs_inspection?(agent_run)
            Containers::RetainFailedWorkspace.call(agent_run: agent_run, container_id: agent_run.container_id,
              reason: "terminal_failure_inspection") if agent_run.container_id.present?
            handle_needs_input(client, agent_run, agent_summary, no_output_next_action(agent_run))
            agent_run.fail!(error: "No-output post-processing could not be completed; inspect the terminal assessment.")
            agent_run.log!("system", "Terminal assessment requires inspection; workspace recovery remains policy-bound")
          else
            handle_needs_input(client, agent_run, agent_summary, no_output_next_action(agent_run))
            agent_run.complete!
            agent_run.log!("system", "Completed without PR: #{outcome}")
          end
        when "continue"
          record_no_progress_outcome(agent_run, issue, outcome:)
          agent_run.complete!
          agent_run.log!("system", "Completed without PR: #{outcome}")
        when "delivered"
          handle_recommend_close(client, agent_run, agent_summary, delivered: true)
          agent_run.complete!
          agent_run.log!("system", "Completed without PR: #{outcome}")
        when "blocked"
          handle_technical_block(client, agent_run)
          agent_run.complete!
          agent_run.log!("system", "Completed without PR: #{outcome}")
        else
          handle_recommend_close(client, agent_run, agent_summary)
          record_no_progress_outcome(agent_run, issue, outcome:)
          agent_run.complete!
          agent_run.log!("system", "Completed without PR: #{outcome}")
        end

        resolve_obsolete_technical_block(agent_run, outcome)

        logger.info(
          message: "agent_execution.no_output_issue_run",
          agent_run_id: agent_run_id,
          outcome: outcome,
          issue_id: issue.id
        )

        ProcessRunQueueJob.perform_later

        { agent_run_id: agent_run_id, outcome: outcome }
      end
    rescue ExecutionChanged, RunStateChanged => error
      outcome = error.is_a?(ExecutionChanged) ? "execution_changed" : "run_state_changed"
      logger.info(message: "agent_execution.no_output_run_changed", agent_run_id: agent_run_id, outcome: outcome)
      { agent_run_id: agent_run_id, outcome: outcome, skipped: true }
    end

    private

    # @spec NO-OUTPUT-ISSUE-009
    def record_no_progress_outcome(agent_run, issue, outcome:)
      agent_run.update!(reconciliation: agent_run.reconciliation.merge(
        "no_progress" => {
          "outcome" => outcome,
          "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
          "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue)
        }
      ))
    end

    # Determines the correct outcome for this run based on output presence
    # and evidence that the agent actually performed work. Defense in depth:
    # even if RunAgentActivity failed to detect a provider error, this check
    # prevents credit/quota errors from being misclassified as recommend_close.
    def classify_outcome(agent_run, output_present, evidence, no_code_required_rationale)
      diagnostic_output = evidence.fetch(:output)
      diagnostics = evidence.fetch(:diagnostics)
      supersede_stale_terminal_failure(agent_run, evidence)
      if diagnostics.any?
        return "infrastructure_error" unless output_present && agent_run.observable_main_agent_work?

        assessment = assess_terminal_failure(agent_run, evidence)
        return "needs_input" unless assessment && assessment["outcome"] != "inconclusive"
        return "infrastructure_error" unless assessment.fetch("outcome") == "not_terminal"
      end

      unless output_present
        return "provider_error" if provider_error_output?(diagnostic_output)
        return "infrastructure_error" if infrastructure_error_output?(diagnostic_output)

        return "infrastructure_error"
      end

      # A completed main runner attempt with output is the provider-neutral
      # evidence of work. It excludes smoke preflight and post-run commands,
      # unlike streaming turns, and remains reliable while iterations is not
      # populated. Confirm provider/infrastructure errors first.
      unless agent_run.observable_main_agent_work?
        return "provider_error" if provider_error_output?(diagnostic_output)
        return "infrastructure_error" if infrastructure_error_output?(diagnostic_output)

        return "infrastructure_error"
      end

      return "no_code_required" if no_code_required_rationale.present?

      no_output_disposition_for(agent_run, diagnostic_output).fetch("disposition")
    end

    # A run's prose is untrusted semantic input: output presence can establish
    # that work was attempted, never that the source issue is resolved. Persist
    # the typed assessment before acting so retries do not make a second request
    # or turn an unchanged run into a different decision.
    def no_output_disposition_for(agent_run, diagnostic_output) # @spec NO-OUTPUT-ISSUE-010 NO-OUTPUT-ISSUE-011 NO-OUTPUT-ISSUE-012
      persisted = agent_run.reconciliation.to_h["no_output_disposition"]
      continuation_authorized = continuation_authorized?(agent_run)
      revision = no_output_disposition_revision(agent_run.issue, diagnostic_output)
      return persisted if valid_no_output_disposition?(persisted, continuation_authorized:) &&
        agent_run.reconciliation.to_h["no_output_disposition_revision"] == revision

      assessment = Llm::AssessNoOutputDisposition.call(
        agent_run:, diagnostic_output:, continuation_authorized:
      )
      agent_run.update!(reconciliation: agent_run.reconciliation.merge(
        "no_output_disposition" => assessment,
        "no_output_disposition_revision" => revision,
        "no_output_disposition_source" => "assessment"
      ))
      assessment
    rescue Llm::AssessNoOutputDisposition::DispositionFailure, AgentHarness::ConfigurationError
      fallback_no_output_disposition(agent_run, diagnostic_output)
    end

    def valid_no_output_disposition?(assessment, continuation_authorized:)
      Llm::AssessNoOutputDisposition.valid_disposition?(assessment, continuation_authorized:)
    end

    def continuation_authorized?(agent_run)
      decision = Automation::EffectivePolicy.call(
        project: agent_run.project,
        phase: Automation::Phases::CODING,
        work_item: agent_run.issue,
        trigger: :automatic
      )
      return false unless decision.permitted?
      return true if decision.source == :continuation_grant

      Issues::AutoPickProjectGate.call(agent_run.project) &&
        Automation::FeatureActivation.issue_auto_pick_trigger(
          project: agent_run.project, issue: agent_run.issue
        ).present?
    end

    def fallback_no_output_disposition(agent_run, diagnostic_output)
      assessment = {
        "disposition" => "needs_input",
        "rationale" => "Paid could not validate whether this no-PR run resolved the issue.",
        "next_action" => "Review the run output and state the remaining work or closure rationale before re-triggering."
      }
      agent_run.update!(reconciliation: agent_run.reconciliation.merge(
        "no_output_disposition" => assessment,
        "no_output_disposition_revision" => no_output_disposition_revision(agent_run.issue, diagnostic_output),
        "no_output_disposition_source" => "unavailable"
      ))
      assessment
    end

    def no_output_disposition_revision(issue, diagnostic_output)
      Llm::AssessNoOutputDisposition.input_revision(issue:, diagnostic_output:)
    end

    def no_output_next_action(agent_run)
      if terminal_failure_needs_inspection?(agent_run)
        return terminal_failure_inspection_action(agent_run)
      end

      agent_run.reconciliation.to_h.dig("no_output_disposition", "next_action")
    end

    # Parses the agent's declared no-code-required rationale from the
    # classification output window. Returns nil unless both the declaration
    # marker and a non-blank rationale block are present, so a malformed
    # declaration (marker with no rationale) falls through to the existing
    # classification heuristics instead of silently completing the issue with
    # no human-visible reason.
    def parse_no_code_required_rationale(summary)
      return nil if summary.blank?
      return nil unless summary.match?(NO_CODE_REQUIRED_DECLARATION_PATTERN)

      summary[NO_CODE_REQUIRED_RATIONALE_PATTERN, 1]&.strip.presence
    end

    def provider_error_output?(text)
      return false if text.blank?

      normalized_text(text).each_line.any? { |line| provider_error_signal_line?(line) }
    end

    def provider_error_redaction_line?(text)
      return false if text.blank?

      provider_error_redaction_patterns.any? { |pattern| text.match?(pattern) }
    end

    def infrastructure_error_output?(text)
      return false if text.blank?

      INFRASTRUCTURE_ERROR_PATTERNS.any? { |pattern| text.match?(pattern) }
    end

    def auto_rejected_tool_permission_output?(text)
      text.match?(TOOL_PERMISSION_REJECTED_PATTERN) &&
        text.match?(PERMISSION_REQUESTED_PATTERN)
    end

    # @spec NO-OUTPUT-ISSUE-013
    def terminal_failure_diagnostics(logs)
      permission_pair = auto_rejected_tool_permission_output?(normalized_text(logs.map(&:content).join("\n")))
      patterns = TERMINAL_INFRASTRUCTURE_ERROR_PATTERNS.transform_values { |pattern| [ pattern ] }
      patterns["permission_rejected"] += [ PERMISSION_REQUESTED_PATTERN, TOOL_PERMISSION_REJECTED_PATTERN ] if permission_pair
      logs.filter_map do |log|
        text = normalized_text(log.content)
        relevant = patterns.select { |_kind, entries| entries.any? { |pattern| text.match?(pattern) } }
        next if relevant.empty?

        excerpt, complete = diagnostic_excerpt(text, relevant.values.flatten)
        { id: log.id, stream: log.log_type, content: excerpt, kinds: relevant.keys, complete: complete }
      end
    end

    def diagnostic_excerpt(text, patterns)
      return [ text, true ] if text.length <= DIAGNOSTIC_EXCERPT_LIMIT

      ranges = []
      complete = true
      patterns.each do |pattern|
        matches = 0
        text.scan(pattern) do
          match = Regexp.last_match
          matches += 1
          if matches > DIAGNOSTIC_MATCH_LIMIT
            complete = false
            break
          end
          ranges << [ [ match.begin(0) - 120, 0 ].max, [ match.end(0) + 120, text.length ].min ]
        end
      end
      merged = []
      ranges.sort.each do |start, finish|
        if merged.any? && start <= merged.last.last
          merged.last[1] = [ merged.last.last, finish ].max
        else
          merged << [ start, finish ]
        end
      end
      excerpt = merged.map { |start, finish| text[start...finish] }.join("\n[…]\n")
      [ excerpt.first(DIAGNOSTIC_EXCERPT_LIMIT), complete && excerpt.length <= DIAGNOSTIC_EXCERPT_LIMIT ]
    end

    def classification_evidence_for(agent_run)
      logs = agent_run.agent_run_logs
      start = logs.where(log_type: "system").where("content LIKE ?", "Starting % agent in container")
        .order(created_at: :desc, id: :desc).first
      logs = if start
        logs.where("id > ?", start.id)
      elsif agent_run.started_at
        logs.where(created_at: agent_run.started_at..)
      else
        logs
      end
      entries = logs.where(log_type: %w[stdout stderr]).order(created_at: :desc, id: :desc)
        .limit(CLASSIFICATION_LOG_LIMIT).to_a.reverse
      output = normalized_text(entries.map(&:content).join("\n"))
      diagnostics = terminal_failure_diagnostics(entries)
      boundary = [ agent_run.started_at&.utc&.iso8601(6), start&.id, agent_run.status ]
      revision = Digest::SHA256.hexdigest([ boundary.first(2), diagnostics, output, agent_run.runners_attempted ].to_json)
      { output: output, diagnostics: diagnostics, boundary: boundary, revision: revision }
    end

    def assert_same_execution!(expected, current)
      raise ExecutionChanged unless expected.fetch(:boundary).first(2) == current.fetch(:boundary).first(2)
      raise RunStateChanged unless expected.fetch(:boundary).last == current.fetch(:boundary).last
    end

    def revalidate_classification(agent_run, evidence, outcome)
      agent_run.with_lock do
        current = classification_evidence_for(agent_run)
        assert_same_execution!(evidence, current)
        next outcome if current.fetch(:revision) == evidence.fetch(:revision)

        persist_terminal_failure(agent_run, current, assessment: nil, source: "unavailable", reason: "evidence_changed")
        "needs_input"
      end
    end

    def supersede_stale_terminal_failure(agent_run, evidence)
      saved = agent_run.reconciliation.to_h["terminal_failure"].to_h
      return if saved.empty? || saved["source"] == "superseded" || saved["revision"] == evidence.fetch(:revision)

      agent_run.with_lock do
        assert_same_execution!(evidence, classification_evidence_for(agent_run))
        saved = agent_run.reconciliation.to_h["terminal_failure"].to_h
        next if saved["revision"] == evidence.fetch(:revision)

        agent_run.update!(reconciliation: agent_run.reconciliation.merge(
          "terminal_failure" => saved.merge("source" => "superseded")
        ))
      end
    end

    def cached_terminal_assessment(agent_run, evidence)
      saved = agent_run.reconciliation.to_h["terminal_failure"].to_h
      return unless saved["revision"] == evidence.fetch(:revision) && saved["source"] == "assessment"

      saved["assessment"] if Llm::AssessTerminalFailure.valid_assessment?(saved["assessment"], diagnostics: evidence.fetch(:diagnostics))
    end

    def assess_terminal_failure(agent_run, evidence)
      cached = cached_terminal_assessment(agent_run, evidence)
      return cached if cached

      assessment = Llm::AssessTerminalFailure.call(agent_run:, diagnostics: evidence.fetch(:diagnostics), diagnostic_output: evidence.fetch(:output))
      unless Llm::AssessTerminalFailure.valid_assessment?(assessment, diagnostics: evidence.fetch(:diagnostics))
        raise Llm::AssessTerminalFailure::AssessmentFailure.new(reason: "invalid_response")
      end

      record_terminal_failure(agent_run, evidence, assessment: assessment, source: "assessment")
    rescue Llm::AssessTerminalFailure::AssessmentFailure => error
      record_terminal_failure(agent_run, evidence, assessment: nil, source: "unavailable", reason: error.reason)
    end

    def record_terminal_failure(agent_run, evidence, assessment:, source:, reason: nil)
      agent_run.with_lock do
        current = classification_evidence_for(agent_run)
        assert_same_execution!(evidence, current)
        if current.fetch(:revision) != evidence.fetch(:revision)
          next persist_terminal_failure(agent_run, current, assessment: nil, source: "unavailable", reason: "evidence_changed")
        end
        cached = cached_terminal_assessment(agent_run, current)
        next cached if cached

        persist_terminal_failure(agent_run, evidence, assessment: assessment, source: source, reason: reason)
      end
    end

    def persist_terminal_failure(agent_run, evidence, assessment:, source:, reason: nil)
      agent_run.update!(reconciliation: agent_run.reconciliation.merge(
        "terminal_failure" => {
          "revision" => evidence.fetch(:revision), "assessment" => assessment, "source" => source, "reason" => reason,
          "logs" => evidence.fetch(:diagnostics).map { |entry| entry.slice(:id, :stream, :kinds, :complete) }
        }
      ))
      assessment
    end

    def terminal_failure_inspection_action(agent_run)
      case agent_run.reconciliation.to_h.dig("terminal_failure", "reason")
      when "authentication_unavailable"
        "Reconnect an eligible assessment runner credential, then inspect the terminal failure evidence."
      when "configuration_unavailable"
        "Configure an eligible assessment runner, then inspect the terminal failure evidence."
      when "evidence_budget_exceeded"
        "Review the current terminal failure logs manually; the evidence exceeds automated assessment capacity."
      else
        "Inspect the current attempt's terminal failure evidence before deciding whether to resume or close this issue."
      end
    end

    def terminal_failure_needs_inspection?(agent_run)
      saved = agent_run.reconciliation.to_h["terminal_failure"].to_h
      saved["source"] == "unavailable" || (saved["source"] == "assessment" && saved.dig("assessment", "outcome") == "inconclusive")
    end

    def provider_error_classification_patterns
      @provider_error_classification_patterns ||= begin
        combined = RunnerSupport.aggregated_error_classification_patterns(:quota) + SUPPLEMENTARY_ERROR_PATTERNS
        combined.reject { |pattern| redaction_only_pattern?(pattern) }.uniq
      end
    end

    def provider_error_upstream_patterns
      @provider_error_upstream_patterns ||= RunnerSupport.aggregated_error_classification_patterns(:quota)
    end

    def provider_error_redaction_patterns
      @provider_error_redaction_patterns ||= RunnerSupport.aggregated_error_classification_patterns(:quota) +
        SUPPLEMENTARY_ERROR_PATTERNS
    end

    def provider_error_signal_line?(line)
      normalized_line = normalized_text(line)
      return false if normalized_line.blank?

      return true if provider_error_classification_patterns.any? { |pattern| normalized_line.match?(pattern) }

      provider_error_upstream_patterns.any? { |pattern| normalized_line.match?(pattern) } &&
        !provider_error_redaction_line?(normalized_line)
    end

    def redaction_only_pattern?(pattern)
      COMMENT_REDACTION_ONLY_PATTERNS.any? do |redaction_pattern|
        pattern.source == redaction_pattern.source && pattern.options == redaction_pattern.options
      end
    end

    def normalized_text(text)
      text.to_s.encode("UTF-8", invalid: :replace, undef: :replace, replace: "\uFFFD").strip
    end

    def handle_provider_error(client, agent_run, agent_summary)
      agent_run.fail!(error: "Provider error detected in output: #{agent_summary.to_s.truncate(500)}")
      agent_run.log!("system", "Failed: provider error detected in output (not a real agent response)")
      return unless transition_issue_to_failed(agent_run)
      remove_trigger_labels(client, agent_run.project, agent_run.issue, agent_run.id)
    end

    def handle_infrastructure_error(client, agent_run, agent_summary)
      record = agent_run.reconciliation.to_h["terminal_failure"].to_h
      failure = record["assessment"] if record["source"] == "assessment"
      error = if failure && failure["outcome"] != "not_terminal"
        stream = agent_run.reconciliation.dig("terminal_failure", "logs")
          .find { |log| log["id"] == failure["log_id"] }&.fetch("stream")
        "Infrastructure failure: #{failure.fetch('outcome')} (#{stream} log ##{failure.fetch('log_id')})"
      else
        "Infrastructure error detected in output: #{agent_summary.to_s.truncate(500)}"
      end
      agent_run.fail!(error: error)
      agent_run.log!("system", "Failed: infrastructure error detected in output (container/sandbox failure)")
      return unless transition_issue_to_failed(agent_run)
      remove_trigger_labels(client, agent_run.project, agent_run.issue, agent_run.id)
    end

    # Transitions the issue to "failed" so it doesn't stay stuck in
    # "in_progress". This mirrors MarkAgentRunFailedActivity's issue
    # state handling — necessary here because this activity runs on
    # the success path, so MarkAgentRunFailedActivity won't execute.
    def transition_issue_to_failed(agent_run)
      issue = agent_run.issue
      return unless issue

      transition_issue_unless_manual_review(issue) do
        issue.update!(paid_state: "failed") if issue.paid_state != "failed"
        true
      end
    end

    def handle_needs_input(client, agent_run, agent_summary, next_action = nil)
      project = agent_run.project
      issue = agent_run.issue
      guidance = next_action.presence || "A trusted collaborator should reply with the details required to continue."
      transitioned = transition_issue_unless_manual_review(issue) do
        issue.update!(paid_state: "needs_input", needs_input_questions: [ guidance ])
      end
      return unless transitioned

      add_needs_input_label(client, project, issue)
      remove_recommend_close_label(client, project, issue, agent_run.id)
      remove_trigger_labels(client, project, issue, agent_run.id)
      post_needs_input_comment(client, agent_run, agent_summary, guidance)
    end

    # The agent explicitly declared this issue's work complete without a code
    # change (e.g. an umbrella/verification issue whose closeout scope is
    # docs/follow-ups). Distinct from recommend_close: this is an
    # agent-asserted completion, so the issue is marked `completed` (the same
    # paid_state used elsewhere for no-PR runs that finished the requested
    # work) rather than parked for human triage.
    #
    # `completed` is not terminal on its own: DefaultCandidateSource's
    # completed-issue recovery path re-includes open completed issues whose
    # last automatic run finished without a PR, so it would otherwise re-pick
    # this issue and loop forever since the agent will likely declare
    # no-code-required again. `no_code_required_at` marks this specific
    # completion as agent-asserted-terminal so auto-pick excludes it; only a
    # manually triggered run can pick an ordinary issue up again. Epic
    # umbrellas may re-enter after newly linked work resolves.
    def handle_no_code_required(client, agent_run, rationale) # @spec NO-OUTPUT-ISSUE-006
      project = agent_run.project
      issue = agent_run.issue
      completed = transition_issue_unless_manual_review(issue) do
        issue.complete_unless_reopen_review_pending!(no_code_required_at: Time.current)
      end
      return unless completed

      remove_trigger_labels(client, project, issue, agent_run.id)
      remove_needs_input_label(client, project, issue, agent_run.id)
      remove_recommend_close_label(client, project, issue, agent_run.id)
      post_no_code_required_comment(client, agent_run, rationale)
    end

    # @spec NO-OUTPUT-ISSUE-012
    def handle_recommend_close(client, agent_run, agent_summary, delivered: false)
      project = agent_run.project
      issue = agent_run.issue
      transitioned = transition_issue_unless_manual_review(issue) do
        next false if issue.paused? && issue.paid_state != "needs_input"

        attributes = { paid_state: "recommend_close" }
        attributes[:needs_input_questions] = nil if issue.paid_state == "needs_input"
        issue.update!(attributes)
        true
      end
      if transitioned
        remove_trigger_labels(client, project, issue, agent_run.id) unless issue.paused?
        remove_needs_input_label(client, project, issue, agent_run.id)
        add_recommend_close_label(client, project, issue)
      end
      post_recommend_close_comment(client, agent_run, agent_summary, delivered:)
    end

    def transition_issue_unless_manual_review(issue)
      issue.with_lock do
        next false if issue.paid_state == "manual_review"

        yield
      end
    end

    def handle_technical_block(client, agent_run) # @spec NO-OUTPUT-ISSUE-012
      blocker = agent_run.reconciliation.dig("no_output_disposition", "blocker")
      issue = agent_run.issue
      return unless blocker && issue

      issue.with_lock do
        if issue.paid_state == "needs_input"
          issue.update!(paused: true, paid_state: "in_progress", needs_input_questions: nil)
        elsif !issue.paused?
          issue.update!(paused: true)
        end
      end
      remove_needs_input_label(client, agent_run.project, issue, agent_run.id) unless issue.paid_state == "manual_review"
      Notifications::Publish.call(
        account: agent_run.project.account,
        source: "no_output_technical_block",
        subject: issue,
        severity: :error,
        blocking: true,
        nav_section: "projects",
        title: "No-output work is technically blocked",
        description: blocker.fetch("prerequisite"),
        metadata: {
          "blocker_kind" => blocker.fetch("kind"),
          "prerequisite" => blocker.fetch("prerequisite"),
          "release_condition" => blocker.fetch("release_condition"),
          "remediation_steps" => [ blocker.fetch("prerequisite"), blocker.fetch("release_condition") ]
        }
      )
    end

    # @spec NO-OUTPUT-ISSUE-012
    def resolve_obsolete_technical_block(agent_run, outcome)
      return unless %w[delivered recommend_close continue needs_input no_code_required].include?(outcome)
      return if outcome == "needs_input" && terminal_failure_needs_inspection?(agent_run)
      return if outcome == "needs_input" && agent_run.reconciliation["no_output_disposition_source"] != "assessment"
      return if outcome == "no_code_required" && agent_run.issue.paid_state != "completed"

      Notifications::Resolve.call(
        account: agent_run.project.account,
        source: "no_output_technical_block",
        subject: agent_run.issue
      )
    end

    def mark_complete_without_issue(agent_run)
      agent_run.complete!
      agent_run.log!("system", "Completed without PR: no_changes")
      ProcessRunQueueJob.perform_later
      { agent_run_id: agent_run.id, outcome: "no_changes" }
    end

    def triggering_label_for(project)
      if project.automation_on_label_enabled? && project.automation_label_name.present?
        project.automation_label_name
      else
        project.label_for_stage("build")
      end
    end

    def add_needs_input_label(client, project, issue)
      return if upstream_issue_write_skipped?(project, "add_needs_input_label", issue: issue)

      label = project.label_for_stage("needs_input") || PAID_NEEDS_INPUT_LABEL
      Projects::EnsureStandardLabels.call_best_effort(project: project, logger: logger)
      add_phase_label(client, project, issue.github_number, label)
    end

    def add_recommend_close_label(client, project, issue)
      return if upstream_issue_write_skipped?(project, "add_recommend_close_label", issue: issue)

      label = project.label_for_stage("recommend_close") || PAID_RECOMMEND_CLOSE_LABEL
      Projects::EnsureStandardLabels.call_best_effort(project: project, logger: logger)
      add_phase_label(client, project, issue.github_number, label)
    end

    def remove_needs_input_label(client, project, issue, agent_run_id)
      return if upstream_issue_write_skipped?(project, "remove_needs_input_label", issue: issue, agent_run_id: agent_run_id)

      label = project.label_for_stage("needs_input") || PAID_NEEDS_INPUT_LABEL
      return unless issue.has_label?(label)

      client.remove_label_from_issue(project.full_name, issue.github_number, label)
    rescue GithubClient::Error => e
      logger.warn(
        message: "agent_execution.remove_needs_input_label_failed",
        agent_run_id: agent_run_id,
        issue_number: issue.github_number,
        label: label,
        error: e.message
      )
    end

    def remove_recommend_close_label(client, project, issue, agent_run_id)
      return if upstream_issue_write_skipped?(project, "remove_recommend_close_label", issue: issue, agent_run_id: agent_run_id)

      label = project.label_for_stage("recommend_close") || PAID_RECOMMEND_CLOSE_LABEL
      return unless issue.has_label?(label)

      client.remove_label_from_issue(project.full_name, issue.github_number, label)
    rescue GithubClient::Error => e
      logger.warn(
        message: "agent_execution.remove_recommend_close_label_failed",
        agent_run_id: agent_run_id,
        issue_number: issue.github_number,
        label: label,
        error: e.message
      )
    end

    def remove_trigger_labels(client, project, issue, agent_run_id)
      return unless issue
      return if upstream_issue_write_skipped?(project, "remove_trigger_labels", issue: issue, agent_run_id: agent_run_id)

      labels_to_remove = %w[build plan].filter_map { |stage| project.label_for_stage(stage) }

      if project.automation_on_label_enabled? && project.automation_label_name.present?
        labels_to_remove << project.automation_label_name
      end

      present_labels = labels_to_remove.uniq.select { |label| issue.has_label?(label) }
      return if present_labels.empty?

      result = client.remove_labels_from_issue(project.full_name, issue.github_number, present_labels)
      Array(result&.fetch(:failed, [])).each do |failure|
        logger.warn(
          message: "agent_execution.remove_trigger_label_failed",
          agent_run_id: agent_run_id,
          issue_number: issue.github_number,
          label: failure[:label],
          error: failure[:error]
        )
      end
    rescue GithubClient::Error => e
      logger.warn(
        message: "agent_execution.remove_trigger_label_failed",
        agent_run_id: agent_run_id,
        issue_number: issue.github_number,
        error: e.message
      )
    end

    # Redacts lines that match known provider-error patterns so raw
    # provider error text (e.g. OpenRouter billing URLs, credit balances)
    # is never posted to public GitHub comments.
    def sanitize_summary_for_github(text)
      return text if text.blank?

      text.each_line.reject { |line| provider_error_redaction_line?(line) }.join.strip
    end

    def post_needs_input_comment(client, agent_run, agent_summary, exact_next_action = nil)
      project = agent_run.project
      automation_label = triggering_label_for(project)
      needs_input_label = project.label_for_stage("needs_input") || PAID_NEEDS_INPUT_LABEL
      sanitized_summary = sanitize_summary_for_github(agent_summary)

      lines = [
        NEEDS_INPUT_COMMENT_MARKER,
        "**Needs Input**",
        "",
        "The agent was unable to proceed and did not create a pull request.",
        ""
      ]

      if sanitized_summary.present?
        lines.concat([
          "**Agent output:**",
          "",
          sanitized_summary.truncate(2000),
          ""
        ])
      end

      next_steps = [
        "**Next steps:**",
        "1. #{exact_next_action.presence || "A trusted collaborator should reply to this issue with clarifying details."}",
        "2. Remove the `#{needs_input_label}` label."
      ]

      if automation_label
        next_steps << "3. Add the `#{automation_label}` label to trigger another run."
      else
        next_steps << "3. Re-trigger the automation to start another run."
      end

      next_steps << ""
      lines.concat(next_steps)

      post_issue_explanation_comment(
        client,
        agent_run,
        issue_state: "needs_input",
        marker: NEEDS_INPUT_COMMENT_MARKER,
        message: lines.join("\n"),
        log_message: "agent_execution.needs_input_comment_failed"
      )
    end

    def post_recommend_close_comment(client, agent_run, agent_summary, delivered: false)
      project = agent_run.project
      automation_label = triggering_label_for(project)
      sanitized_summary = sanitize_summary_for_github(agent_summary)

      lines = [
        RECOMMEND_CLOSE_COMMENT_MARKER,
        "**Recommend Close**",
        "",
        delivered ? "Current delivery evidence was found. Paid has not accepted the source issue; use the normal acceptance and closure path." :
          "The agent completed but did not create a pull request. This issue may already be resolved, obsolete, or not actionable.",
        ""
      ]

      if sanitized_summary.present?
        lines.concat([
          "**Agent output:**",
          "",
          sanitized_summary.truncate(2000),
          ""
        ])
      end

      retrigger_instruction = if automation_label
        "add clarifying details and add the `#{automation_label}` label to trigger another run."
      else
        "add clarifying details and re-trigger the automation."
      end

      lines.concat(delivered ? [
        "**Next steps:**",
        "- Review current acceptance evidence and close through the normal closure path only if it is sufficient.",
        ""
      ] : [
        "**Next steps:**",
        "- If this issue is resolved, close it.",
        "- If more work is needed, #{retrigger_instruction}",
        ""
      ])

      post_issue_explanation_comment(
        client,
        agent_run,
        issue_state: "recommend_close",
        marker: RECOMMEND_CLOSE_COMMENT_MARKER,
        message: lines.join("\n"),
        log_message: "agent_execution.recommend_close_comment_failed"
      )
    end

    def post_no_code_required_comment(client, agent_run, rationale)
      # Redaction can empty an otherwise valid rationale (e.g. one that quotes
      # credit/quota wording); say so rather than posting a blank section.
      sanitized_rationale = sanitize_summary_for_github(rationale).presence ||
        "(The agent's rationale was withheld because it matched provider-error redaction rules. See the run logs.)"

      lines = [
        NO_CODE_REQUIRED_COMMENT_MARKER,
        "**Completed — No Code Change Required**",
        "",
        "The agent determined this issue's work is complete and no code change is required.",
        "",
        "**Rationale:**",
        "",
        sanitized_rationale.truncate(2000),
        "",
        "**Next steps:**",
        "- If this rationale is correct, close the issue.",
        "- If more work is needed, reopen with clarifying details and re-trigger the automation.",
        ""
      ]

      post_issue_explanation_comment(
        client,
        agent_run,
        issue_state: "completed",
        marker: NO_CODE_REQUIRED_COMMENT_MARKER,
        message: lines.join("\n"),
        log_message: "agent_execution.no_code_required_comment_failed"
      )
    end

    # @spec NO-OUTPUT-ISSUE-001 NO-OUTPUT-ISSUE-002 NO-OUTPUT-ISSUE-003
    def post_issue_explanation_comment(client, agent_run, issue_state:, marker:, message:, log_message:)
      project = agent_run.project
      issue = agent_run.issue
      if upstream_issue_write_skipped?(project, "post_issue_explanation_comment", issue: issue, agent_run_id: agent_run.id)
        clear_issue_explanation_comment_failure!(agent_run)
        return
      end

      if comment_exists?(client, project, issue, marker)
        clear_issue_explanation_comment_failure!(agent_run)
        return
      end

      client.add_comment(project.full_name, issue.github_number, message)
      clear_issue_explanation_comment_failure!(agent_run)
    rescue GithubClient::Error => e
      record_issue_explanation_comment_failure!(agent_run, issue_state: issue_state, marker: marker, error: e.message)
      logger.warn(
        message: log_message,
        agent_run_id: agent_run.id,
        issue_number: issue.github_number,
        error: e.message
      )
    end

    def record_issue_explanation_comment_failure!(agent_run, issue_state:, marker:, error:)
      metadata = agent_run.external_metadata.is_a?(Hash) ? agent_run.external_metadata.deep_dup : {}
      metadata[ISSUE_EXPLANATION_COMMENT_FAILURE_KEY] = {
        "issue_state" => issue_state,
        "marker" => marker,
        "error" => error.to_s.truncate(500),
        "recorded_at" => Time.current.iso8601
      }
      agent_run.update!(
        error_message: issue_explanation_comment_failure_summary(issue_state),
        external_metadata: metadata
      )
    end

    def clear_issue_explanation_comment_failure!(agent_run)
      metadata = agent_run.external_metadata.is_a?(Hash) ? agent_run.external_metadata.deep_dup : {}
      return unless metadata.delete(ISSUE_EXPLANATION_COMMENT_FAILURE_KEY) || issue_explanation_comment_failure?(agent_run.error_message)

      attributes = { external_metadata: metadata }
      attributes[:error_message] = nil if issue_explanation_comment_failure?(agent_run.error_message)
      agent_run.update!(attributes)
    end

    def issue_explanation_comment_failure_summary(issue_state)
      "#{issue_explanation_comment_failure_label(issue_state)} explanation comment could not be posted to GitHub. Review the run for details."
    end

    def issue_explanation_comment_failure?(error_message)
      error_message.to_s.include?("explanation comment could not be posted to GitHub")
    end

    def issue_explanation_comment_failure_label(issue_state)
      case issue_state
      when "needs_input"
        "Needs-input"
      when "recommend_close"
        "Recommend-close"
      else
        issue_state.to_s.tr("_", "-").humanize
      end
    end

    def comment_exists?(client, project, issue, marker)
      paid_login = paid_comment_author_login(client, project)
      comments = client.recent_issue_comments(project.full_name, issue.github_number)
      comments.any? { |comment| paid_bot_marker_comment?(comment, marker, paid_login) }
    rescue GithubClient::Error => e
      logger.warn(
        message: "agent_execution.fetch_comments_failed",
        issue_number: issue.github_number,
        error: e.message
      )
      false
    end

    # Restrict marker dedupe to Paid-authored comments when we can resolve the
    # author identity. The marker text is unauthenticated plain text, so a
    # human collaborator can forge it and must not be able to suppress the
    # platform's explanation comment. Prefer the configured GitHub App login;
    # PAT-backed projects fall back to the authenticated PAT owner. When
    # neither identity is knowable, fall back to marker-only matching so
    # retries stay idempotent rather than duplicating comments forever.
    def paid_bot_marker_comment?(comment, marker, paid_login)
      return false unless comment.respond_to?(:body) && comment.body&.include?(marker)
      return true if paid_login.nil?

      comment.respond_to?(:user) && comment.user&.login&.downcase == paid_login
    end

    def paid_comment_author_login(client, project)
      project.github_author_login&.downcase || client.authenticated_login
    end
  end
end
