# frozen_string_literal: true

module ReviewThreads
  # Persists reconciliation scope without treating verification failure as new coding work.
  # @spec FOCUSED-RUN-014
  module FollowupAssessment
    KEY = "review_thread_assessment"
    RECOVERY_KEY = "review_feedback_recovery"
    MAX_REQUESTS = 2
    MAX_OOM_REQUESTS = MAX_REQUESTS + 3
    TRACE_FIELDS = %w[ordinal runner_id runner provider model outcome elapsed_ms allocated_ms phase skip_reason
      process_exit_code termination_signal oom_killed memory_peak_bytes memory_limit_bytes memory_baseline_bytes
      memory_observed_peak_anon_bytes memory_observed_peak_file_bytes memory_observed_peak_shmem_bytes
      command_bytes argv_bytes environment_bytes preparation_bytes stdin_bytes diagnostic_status].freeze
    REQUEST_CATEGORIES = %w[success provider_unsuccessful verification_timeout verification_error authentication_unavailable configuration_error rate_limited billing_unavailable quota_exhausted].freeze
    BLOCKING_STATUSES = %w[pending inconclusive unavailable authorized].freeze
    PRESENTATION_STATUSES = %w[pending inconclusive unavailable authorized skipped].freeze
    RELEASE_CONDITION = "Reassess the captured feedback through an explicit normal retry; changed trusted thread evidence, not merely a new head, releases an inconclusive scope."

    module_function

    def recovery_evidence(run)
      state = run.external_metadata[KEY]
      return unless no_change_existing_pr_run?(run) && state.is_a?(Hash)
      return unless state["status"] == "inconclusive" && state["reason"] == "no_supported_resolution"

      head = state["head_sha"]
      versions = state["thread_versions"]
      return unless head.present? && versions.is_a?(Hash) && versions.present? &&
        versions.values.all? { |digest| ContentDigest.valid?(digest) }

      { "source_run_id" => run.id, "head_sha" => head,
        "scope" => recovery_scope(head, versions) }
    end

    def recovery_scope(head_sha, thread_versions)
      Digest::SHA256.hexdigest(JSON.generate([ head_sha, thread_versions.sort ]))
    end

    def recovery_current?(run, head_sha:, thread_versions:)
      recovery = run.external_metadata[RECOVERY_KEY]
      recovery.is_a?(Hash) && head_sha.present? && thread_versions.present? &&
        recovery["head_sha"] == head_sha && recovery["scope"] == recovery_scope(head_sha, thread_versions)
    end

    def recovery_attempted?(runs, evidence)
      runs.where("external_metadata -> ? ->> 'scope' = ?", RECOVERY_KEY, evidence.fetch("scope")).exists?
    end

    def superseded?(run, history:)
      history.where(goal: "create_pr").where.not(status: "cancelled").where("id > ?", run.id).exists?
    end

    def record!(run, status:, reason:, head_sha:, thread_versions:, requests: nil)
      state = { "status" => status, "reason" => reason, "head_sha" => head_sha,
        "thread_versions" => thread_versions.stringify_keys, "recorded_at" => Time.current.utc.iso8601,
        "release_condition" => RELEASE_CONDITION }
      state["requests"] = safe_requests(requests) if requests
      run.with_lock do
        run.update!(external_metadata: run.external_metadata.merge(KEY => state))
      end
      run.log!("system", "agent_execution.review_thread_assessment", metadata: state)
      state
    end

    # @spec FOCUSED-RUN-017
    def record_resolution!(run, head_sha:, resolved_ids:, failed_count:, thread_versions:)
      thread_versions = thread_versions.stringify_keys
      run.with_lock do
        state = run.external_metadata[KEY]
        return unless state.is_a?(Hash) && state["status"] == "authorized" && state["head_sha"] == head_sha

        return unless thread_versions.all? { |id, digest| state.fetch("thread_versions", {})[id.to_s] == digest }

        previous = state["resolution"].to_h
        previous_ids = previous["head_sha"] == head_sha ? Array(previous["resolved_thread_ids"]) : []
        confirmed = (previous_ids + (resolved_ids & thread_versions.keys)).uniq & state.fetch("thread_versions", {}).keys
        resolution = { "head_sha" => head_sha, "resolved_thread_ids" => confirmed,
          "failed_count" => failed_count, "recorded_at" => Time.current.utc.iso8601 }
        run.update!(external_metadata: run.external_metadata.merge(KEY => state.merge("resolution" => resolution)))
        AgentRuns::AdmissionInbox.resolve(run) if failed_count.zero? && confirmed.size == state.fetch("thread_versions").size
      end
    end

    # @spec FOCUSED-RUN-017 FOCUSED-RUN-018
    def summary_for(run)
      return unless no_change_existing_pr_run?(run)

      state = assessment_state_for(run)
      return { status: "not_run", resolved_count: 0, failed_count: 0 } unless state.is_a?(Hash)

      status = state["status"]
      return { status: "unknown", resolved_count: 0, failed_count: 0 } unless PRESENTATION_STATUSES.include?(status)

      result = { status: status, resolved_count: 0, failed_count: 0 }
      resolution = state["resolution"]
      return result unless state["status"] == "authorized" && resolution.is_a?(Hash) &&
        state["head_sha"].present? && resolution["head_sha"] == state["head_sha"]

      result[:resolved_count] = Array(resolution["resolved_thread_ids"]).grep(String).uniq.size
      failed = resolution["failed_count"]
      result[:failed_count] = failed if failed.is_a?(Integer) && failed.positive?
      if result[:resolved_count].positive?
        result[:status] = result[:failed_count].positive? ? "partially_resolved" : "resolved"
      elsif result[:failed_count].positive?
        result[:status] = "resolution_failed"
      end
      result
    end

    # @spec FOCUSED-RUN-018
    def outcome_for(run)
      return unless no_change_existing_pr_run?(run)

      reconciliation = summary_for(run)
      {
        git_changes: "none",
        agent_answer: agent_answer_for(run),
        verification: reconciliation.fetch(:status),
        review_reconciliation: reconciliation
      }
    end

    # @spec FOCUSED-RUN-020
    # A request can contain several attempts. Only the failure actually
    # returned by the router can justify a different verification route.
    def oom_retry_runner(run, state, retry_state = {})
      raw_requests = state["requests"]
      return unless raw_requests.is_a?(Array) && raw_requests.size.between?(1, MAX_REQUESTS) &&
        raw_requests.all? { |request| request.is_a?(Hash) }

      requests = safe_requests(raw_requests)
      return unless requests.is_a?(Array) && requests.size.between?(1, MAX_REQUESTS)
      failure = requests.last
      return unless failure["category"] == "provider_unsuccessful" && failure["retryable"] != false

      trace = failure["trace"]
      return unless trace && trace["selected_attempt_ordinal"]

      selected = trace["attempts"].select { |attempt| attempt["ordinal"] == trace["selected_attempt_ordinal"] }
      return unless selected.one? && selected.first["oom_killed"] == true && selected.first["outcome"] == "unsuccessful_response"

      history = oom_request_history(state, retry_state)
      return unless history.is_a?(Array)
      traces = history.map { |request| request.dig("trace", "attempts") }
      return unless traces.all?(&:present?)

      used = traces.flatten.pluck("runner")
      return unless used.all? { |key| key.is_a?(String) && key.present? }
      used += oom_attempted_runners(state, retry_state)

      candidates = Llm::AssessmentFallback.call(run, timeout: Activities::AssessFollowupReviewThreadsActivity::TIMEOUT)
      (Array(candidates[:fallback_runner_identifiers]) - used).first
    end

    def oom_request_history(state, retry_state = {})
      safe_request_history(Array(retry_state["oom_requests"]) + Array(state["requests"]))
    end

    def safe_request_history(requests)
      return unless requests.all? { |request| request.is_a?(Hash) }

      requests.filter_map { |request| safe_requests([ request ]).first }.uniq.first(MAX_OOM_REQUESTS)
    end

    def oom_runners(retry_state)
      (Array(retry_state["oom_runners"]) + [ retry_state["oom_runner"] ]).filter_map do |runner|
        runner if runner.is_a?(String) && runner.present?
      end.uniq.first(3)
    end

    def oom_attempted_runners(state, retry_state = {})
      requests = oom_request_history(state, retry_state)
      return [] unless requests.is_a?(Array)

      oom_runners(retry_state) + requests.flat_map { |request| request.dig("trace", "attempts").to_a.pluck("runner") }
        .select { |runner| runner.is_a?(String) && runner.present? }.uniq.first(3)
    end

    def safe_requests(requests)
      Array(requests).first(MAX_REQUESTS).filter_map do |request|
        next unless request.is_a?(Hash)

        source = request.stringify_keys
        category = source["category"]
        result = { "category" => REQUEST_CATEGORIES.include?(category) ? category : "verification_error" }
        result["retryable"] = source["retryable"] if [ true, false ].include?(source["retryable"])
        code = source["exit_code"]
        result["exit_code"] = code if code.is_a?(Integer) && (-255..255).cover?(code)
        trace = source["trace"]
        result["trace"] = safe_trace(trace) if trace.is_a?(Hash)
        result
      end
    end

    def no_change_existing_pr_run?(run)
      run.status == "no_output" && run.error_message == "no_changes" &&
        run.goal == "create_pr" && run.source_pull_request_number.present?
    end
    private :no_change_existing_pr_run?

    def assessment_state_for(run)
      run.has_attribute?(KEY) ? run[KEY] : run.external_metadata[KEY]
    end
    private :assessment_state_for

    def agent_answer_for(run)
      attempts = Array(run.runners_attempted).select do |attempt|
        attempt["execution_kind"].blank? || attempt["execution_kind"] == AgentRun::MAIN_AGENT_EXECUTION_KIND
      end
      return "unknown" if attempts.empty?

      attempts.any? { |attempt| run.observable_main_agent_execution?(attempt) } ? "recorded" : "missing"
    end
    private :agent_answer_for

    def safe_trace(trace)
      source = trace.stringify_keys
      attempts = source["attempts"].is_a?(Array) ? source["attempts"].first(5) : []
      result = { "attempts" => attempts.filter_map do |attempt|
        next unless attempt.is_a?(Hash)

        attempt.stringify_keys.slice(*TRACE_FIELDS).transform_values do |value|
          case value
          when String, Symbol then value.to_s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).first(120)
          when Integer then value if value.abs <= 1_000_000_000_000
          when true, false then value
          end
        end.compact
      end }
      selected = source["selected_attempt_ordinal"]
      result["selected_attempt_ordinal"] = selected if selected.is_a?(Integer) && (1..5).cover?(selected)
      result
    end

    # @spec FOCUSED-RUN-019
    def prepare_pending!(run)
      return unless run.existing_pr? && run.goal == "create_pr" && run.focus.in?(%w[review_feedback general label_action ci_fix])

      metadata = prompt_metadata(run)
      return if run.focus == "ci_fix" && !metadata.key?("paired_pr_repair")
      versions = metadata.fetch("review_thread_versions", {})
      return if versions.empty?

      record!(run, status: "pending", reason: "awaiting_assessment",
        head_sha: run.external_metadata["pre_run_head_sha"], thread_versions: versions)
    end

    def prompt_metadata(run)
      run.agent_run_phases.where(phase_key: "prepare_pr_prompt", status: "completed").order(:id).last&.metadata.to_h
    end

    # @spec FOCUSED-RUN-019
    def paired_scope_current?(run, head_sha:, threads:)
      return true unless run.focus.in?(%w[ci_fix review_feedback])

      metadata = prompt_metadata(run)
      pair = metadata["paired_pr_repair"]
      return true unless pair

      admitted_head = pair["head_sha"]
      return false unless admitted_head.present? && admitted_head == run.expected_remote_head_sha
      expected_head = no_change_existing_pr_run?(run) ? admitted_head : run.result_commit_sha
      return false unless head_sha == expected_head
      return false unless threads.one? && threads.first[:id] == pair["thread_id"]

      # GitHub clears the current line when the repair replaces it. Only restore
      # the original location for the capture comparison, never for resolution.
      thread = threads.first
      return false unless thread[:comments].one?

      comment = thread[:comments].first
      if comment[:line].nil? && comment[:original_line].present?
        return false unless comment[:original_line] == pair["line"] && comment[:path] == pair["path"]

        thread = thread.merge(comments: [ comment.merge(line: comment[:original_line]) ])
      end
      versions_for([ thread ], project: run.project) == metadata["review_thread_versions"]
    end

    def versions_for(threads, project:)
      threads.filter_map do |thread|
        comments = Array(thread[:comments]).select do |comment|
          PromptAssembly::Trust.review_thread_author_trusted?(project, comment[:author])
        end
        next if comments.empty?

        [ thread[:id].to_s, ContentDigest.call(thread.merge(comments: comments, comment_count: comments.size)) ]
      end.to_h
    end

    def blocks?(state, head_sha:, threads:, project:)
      return false unless state.is_a?(Hash) && BLOCKING_STATUSES.include?(state["status"])
      return false if head_sha.blank? || threads.empty?
      # An inconclusive verdict outlives unrelated pushes: unchanged anchors mean
      # the new head did not touch the parked threads. Failed or pending
      # assessments stay head-scoped so a new head can retry them.
      return false if state["head_sha"] != head_sha && state["status"] != "inconclusive"

      versions = state["thread_versions"]
      return false unless versions.is_a?(Hash) && versions.present?

      current = versions_for(threads, project: project)
      current.present? && current.keys.to_set == versions.keys.to_set && current.all? do |id, digest|
        ContentDigest.valid?(versions[id]) && versions[id] == digest
      end
    end
  end
end
