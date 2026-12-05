# frozen_string_literal: true

module ReviewThreads
  # Persists reconciliation scope without treating verification failure as new coding work.
  # @spec FOCUSED-RUN-014
  module FollowupAssessment
    KEY = "review_thread_assessment"
    BLOCKING_STATUSES = %w[pending inconclusive unavailable authorized].freeze
    RELEASE_CONDITION = "Reassess the captured feedback through an explicit normal retry; a new head or changed thread evidence permits normal coding admission."

    module_function

    def record!(run, status:, reason:, head_sha:, thread_versions:)
      state = { "status" => status, "reason" => reason, "head_sha" => head_sha,
        "thread_versions" => thread_versions.stringify_keys, "recorded_at" => Time.current.utc.iso8601,
        "release_condition" => RELEASE_CONDITION }
      run.with_lock do
        run.update!(external_metadata: run.external_metadata.merge(KEY => state))
      end
      run.log!("system", "agent_execution.review_thread_assessment", metadata: state)
      state
    end

    def prepare_pending!(run)
      return unless run.existing_pr? && run.goal == "create_pr" && %w[review_feedback general label_action].include?(run.focus)

      phase = run.agent_run_phases.where(phase_key: "prepare_pr_prompt", status: "completed").order(:id).last
      versions = phase&.metadata&.fetch("review_thread_versions", {}) || {}
      return if versions.empty?

      record!(run, status: "pending", reason: "awaiting_assessment",
        head_sha: run.external_metadata["pre_run_head_sha"], thread_versions: versions)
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
      return false if head_sha.blank? || state["head_sha"] != head_sha || threads.empty?

      versions = state["thread_versions"]
      return false unless versions.is_a?(Hash) && versions.present?

      current = versions_for(threads, project: project)
      current.present? && current.keys.to_set == versions.keys.to_set && current.all? do |id, digest|
        ContentDigest.valid?(versions[id]) && versions[id] == digest
      end
    end
  end
end
