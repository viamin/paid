# frozen_string_literal: true

module PullRequests
  # Internal merge stops are independent of human-intervention labels.
  # @spec AUTO-MERGE-012
  module TechnicalMergeBlockers
    MAX_ENTRIES = 10
    FOLLOWUP_METADATA_KEY = "technical_merge_blocker_followup"
    FIELDS = %w[key version head_sha reason owner_issue_id owner_issue_number release_condition recorded_by_id recorded_at].freeze
    UNAVAILABLE = { "key" => "unavailable", "reason" => "Technical blocker state is unavailable; repair its stored record.",
      "release_condition" => "Restore valid blocker state before automatic merging." }.freeze

    module_function

    def entries(issue)
      value = issue.technical_merge_blockers
      return [ UNAVAILABLE ] unless value.is_a?(Array) && value.size <= MAX_ENTRIES
      return [ UNAVAILABLE ] unless value.all? { |entry| valid_entry?(entry) }

      value.map { |entry| entry.slice(*FIELDS) }
    end

    def blocked?(issue) = entries(issue).any? || MainCi::MergeGate.blocked?(issue)

    # @spec AUTO-MERGE-012
    def followup_evidence(issue:, head_sha:, checks:)
      observation = followup_checks(checks)
      blockers = followup_entries(issue)
      return unless observation && blockers && head_sha.is_a?(String) && head_sha.match?(/\A[0-9a-f]{40}\z/)

      evidence = { "issue_id" => issue.id, "pull_request_number" => issue.github_number,
        "head_sha" => head_sha, "entries" => blockers, "checks" => observation }
      evidence unless followup_attempted?(issue, evidence)
    end

    def followup_attempted?(issue, evidence)
      issue.project.agent_runs.where(goal: "create_pr", source_pull_request_number: issue.github_number)
        .where("started_at IS NOT NULL OR status IN (?)", AgentRun::DEDUP_BLOCKING_STATUSES)
        .where("external_metadata -> ? = ?::jsonb", FOLLOWUP_METADATA_KEY, evidence.to_json).exists?
    end

    def followup_current?(issue:, evidence:, head_sha:)
      return false unless evidence.is_a?(Hash) && evidence.keys.all? { |key| key.is_a?(String) } &&
        evidence.keys.sort == %w[checks entries head_sha issue_id pull_request_number]
      return false unless evidence["issue_id"] == issue.id && evidence["pull_request_number"] == issue.github_number
      return false unless head_sha.is_a?(String) && head_sha.match?(/\A[0-9a-f]{40}\z/) && evidence["head_sha"] == head_sha

      observation = followup_checks(evidence["checks"])
      blockers = followup_entries(issue)
      observation.present? && blockers.present? && evidence["checks"] == observation && evidence["entries"] == blockers
    end

    def followup_head(issue)
      provider = Automation::Providers::Resolver.repository_for(issue.project)
      head = provider.fetch_pull_request(repo: issue.project.full_name, number: issue.github_number)&.head_sha
      head if head.is_a?(String) && head.match?(/\A[0-9a-f]{40}\z/)
    end

    def followup_entries(issue)
      return unless issue.is_pull_request? && issue.github_state == "open" && !issue.paused?

      blockers = entries(issue).reject { |entry| entry["key"] == "tdd_review_capability" }
      return if blockers.empty? || blockers.include?(UNAVAILABLE)

      owners = issue.project.issues.where(is_pull_request: false, paused: false,
        id: blockers.pluck("owner_issue_id")).pluck(:id, :github_number).to_h
      return unless blockers.all? { |entry| owners[entry["owner_issue_id"]] == entry["owner_issue_number"] }

      blockers.sort_by { |entry| entry.fetch("key") }
    end

    def followup_checks(checks)
      return unless checks.is_a?(Array) && checks.any? && checks.all? { |check| check.is_a?(Hash) }

      observation = checks.map { |check| check.stringify_keys.slice("id", "name", "status", "conclusion") }
      return unless observation.all? { |check| check["status"] == "completed" && %w[success neutral skipped].include?(check["conclusion"]) }

      observation.sort_by { |check| [ check["name"].to_s, check["id"].to_s ] }
    end

    # @spec AUTO-MERGE-012 OPERATOR-INBOX-002K
    def blocked_issue_ids(issues)
      issues.select { |issue| entries(issue).any? }.map(&:id) | MainCi::MergeGate.blocked_issue_ids(issues)
    end

    def diagnostics(issue)
      blockers = entries(issue)
      if MainCi::MergeGate.blocked?(issue)
        blockers += [ { "key" => "main_ci_recovery", "reason" => "Required default-branch full CI is not verified green.",
          "release_condition" => "Repair and fully verify current main, or verify the recorded recovery PR." } ]
      end
      blockers.map do |entry|
        { "signal" => "technical_merge_blocker", "status" => "failed", "reason_code" => "technical_merge_blocked",
          "sanitized_message" => entry.fetch("reason"), "next_action" => entry.fetch("release_condition"),
          "responsibility" => "agent", "technical_blocker" => entry }
      end
    end

    def record!(issue:, actor:, key:, head_sha:, reason:, owner_issue_id:, release_condition:)
      authorize!(issue, actor)
      validate_key!(key)
      validate_head!(head_sha)
      validate_text!(reason, "reason", 500)
      validate_text!(release_condition, "release condition", 500)
      owner = issue.project.issues.where(is_pull_request: false).find(owner_issue_id)
      entry = { "key" => key, "version" => SecureRandom.uuid, "head_sha" => head_sha,
        "reason" => reason, "owner_issue_id" => owner.id, "owner_issue_number" => owner.github_number,
        "release_condition" => release_condition,
        "recorded_by_id" => actor.id, "recorded_at" => Time.current.iso8601 }
      issue.with_lock do
        current = writable_entries!(issue).reject { |item| item.fetch("key") == key }
        raise ArgumentError, "At most #{MAX_ENTRIES} technical blockers are supported" if current.size >= MAX_ENTRIES

        issue.update!(technical_merge_blockers: current + [ entry ])
        Audit::RecordEvent.call(action: "pull_request.technical_blocker_recorded", actor:, subject: issue, metadata: entry)
      end
      entry
    end

    def resolve!(issue:, actor:, key:, version:, head_sha:, evidence:)
      authorize!(issue, actor)
      validate_key!(key)
      validate_head!(head_sha)
      validate_text!(evidence, "resolution evidence", 1000)
      inspected = writable_entries!(issue.reload).find { |item| item.fetch("key") == key }
      raise ArgumentError, "Technical blocker changed; inspect the current entry" unless inspected && inspected["version"] == version

      provider = Automation::Providers::Resolver.repository_for(issue.project)
      current_head = provider.fetch_pull_request(repo: issue.project.full_name, number: issue.github_number).head_sha
      raise ArgumentError, "PR head changed; revalidate the resolution" unless current_head == head_sha

      issue.with_lock do
        current = writable_entries!(issue)
        entry = current.find { |item| item.fetch("key") == key }
        raise ArgumentError, "Technical blocker changed; inspect the current entry" unless entry && entry["version"] == version

        issue.update!(technical_merge_blockers: current.reject { |item| item.fetch("key") == key })
        Audit::RecordEvent.call(action: "pull_request.technical_blocker_resolved", actor:, subject: issue,
          metadata: { blocker: entry, head_sha:, evidence: })
      end
      entries(issue)
    end

    # The scanner has already fetched the native PR head and purpose-bound
    # review evidence. Keep its optimistic version check inside the lock so an
    # older observation cannot clear a refreshed stop.
    def resolve_observed!(issue:, actor:, key:, version:, head_sha:, evidence:)
      authorize!(issue, actor)
      validate_key!(key)
      validate_head!(head_sha)
      validate_text!(evidence, "resolution evidence", 1000)

      issue.with_lock do
        current = writable_entries!(issue)
        entry = current.find { |item| item.fetch("key") == key }
        unless entry && entry["version"] == version && entry["head_sha"] == head_sha
          raise ArgumentError, "Technical blocker changed; inspect the current entry"
        end

        issue.update!(technical_merge_blockers: current.reject { |item| item.fetch("key") == key })
        Audit::RecordEvent.call(action: "pull_request.technical_blocker_resolved", actor:, subject: issue,
          metadata: { blocker: entry, head_sha:, evidence: })
      end
      entries(issue)
    end

    def authorize!(issue, actor)
      raise Pundit::NotAuthorizedError unless actor && Pundit.policy!(actor, issue.project).manage_issues?
      raise ArgumentError, "An open pull request is required" unless issue.is_pull_request? && issue.github_state == "open"
    end

    def validate_key!(key)
      raise ArgumentError, "Invalid technical blocker key" unless key.is_a?(String) && key.match?(/\A[a-z][a-z0-9_]{0,47}\z/)
    end

    def validate_head!(head)
      raise ArgumentError, "A full observed head SHA is required" unless head.is_a?(String) && head.match?(/\A[0-9a-f]{40}\z/)
    end

    def validate_text!(value, name, limit)
      raise ArgumentError, "Invalid #{name} (1–#{limit} characters)" unless value.is_a?(String) && value.present? && value.length <= limit
    end

    def writable_entries!(issue)
      result = entries(issue)
      raise ArgumentError, "Technical blocker state is unavailable" if result.include?(UNAVAILABLE)

      result
    end

    def valid_entry?(entry)
      entry.is_a?(Hash) && (FIELDS - entry.keys).empty? &&
        entry["key"].is_a?(String) && entry["key"].match?(/\A[a-z][a-z0-9_]{0,47}\z/) &&
        entry["version"].is_a?(String) && entry["version"].length == 36 &&
        entry["head_sha"].is_a?(String) && entry["head_sha"].match?(/\A[0-9a-f]{40}\z/) &&
        %w[reason release_condition].all? { |field| entry[field].is_a?(String) && entry[field].present? && entry[field].length <= 500 } &&
        entry["owner_issue_id"].is_a?(Integer) && entry["owner_issue_number"].is_a?(Integer) && entry["recorded_by_id"].is_a?(Integer) &&
        entry["recorded_at"].is_a?(String) && entry["recorded_at"].length <= 40
    end
  end
end
