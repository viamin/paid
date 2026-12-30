# frozen_string_literal: true

module PartialCloseouts
  # Durable, idempotent recovery state for the post-push source-closure gate.
  # @spec PARTIAL-CLOSEOUT-044 PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-061 PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-073
  class SourceClosureRecovery
    AUTOMATIC_CLAIM = Object.new.freeze
    KEY = "source_closure_recovery"
    RETRY_DELAY = 10.minutes
    # A comparison names what the guard saw, not what it concluded: an
    # unavailable provider answer is neither drift nor success.
    REVISION_COMPARISONS = %w[verified moved missing unavailable].freeze
    RESUMABLE_STOPS = %w[
      automatic_recovery_budget_exhausted automatic_recovery_authorization_withdrawn
      automatic_recovery_paused automatic_recovery_source_untrusted
      automatic_recovery_policy_withdrawn automatic_recovery_cost_budget_exhausted
      automatic_recovery_delivery_missing
    ].freeze

    # Read persisted limits rather than an association cached before a settings change.
    # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061
    def self.project_limits(agent_run)
      Project.uncached do
        Project.select(:id, :source_closure_automatic_max_attempts, :source_closure_operator_max_attempts)
          .find(agent_run.project_id)
      end
    end

    # @spec PARTIAL-CLOSEOUT-061
    def self.release_timed_out_claim!(agent_run:, attempt:, claimed_at:)
      agent_run.with_lock do
        state = agent_run.reconciliation[KEY]
        next unless agent_run.waiting_recovery? && state.is_a?(Hash)
        next unless state["recovery_attempt"] == attempt && state["claimed_at"] == claimed_at && claimed_at.present?
        next unless state["next_retry_at"].blank? && state["stop_reason"].blank?

        count = state.fetch("automatic_recovery_attempt", attempt)
        reason = if count >= project_limits(agent_run).effective_source_closure_automatic_max_attempts
          "automatic_recovery_budget_exhausted"
        else
          "automatic_recovery_delivery_missing"
        end
        recovery = state.merge("claimed_at" => nil, "stop_reason" => reason)
        agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => recovery))
      end
    end

    def self.park!(...) = new(...).park!
    def self.claim!(...) = new(...).claim!
    def self.release_claim!(...) = new(...).release_claim!
    def self.record_assessment_request!(...) = new(...).record_assessment_request!
    def self.record_revision_observation!(...) = new(...).record_revision_observation!
    def self.operator_admission(...) = new(...).operator_admission
    def self.claim_active?(...) = new(...).claim_active?
    def self.observed_revision(agent_run)
      observation = agent_run.reconciliation.dig(KEY, "revision_observation")
      return unless observation.is_a?(Hash) && observation["comparison"] == "moved"

      observation["observed_head_sha"].presence
    end

    def self.resume_automatic!(...) = new(...).resume_automatic!
    def self.release_resumption!(...) = new(...).release_resumption!
    def self.reconcile_overdue_schedule!(...) = new(...).reconcile_overdue_schedule!

    def self.automatic_resumption_candidates
      AgentRun.joins(:project).where(status: "waiting_recovery", projects: { active: true, auto_pick_enabled: true })
        .where("reconciliation -> :key ->> 'stop_reason' IN (:stops)", key: KEY, stops: RESUMABLE_STOPS)
        .where("reconciliation -> :key ->> 'failure_category' IN (:categories)",
          key: KEY, categories: Llm::AnalyzePartialCloseout::RECOVERABLE_CATEGORIES)
        .where("reconciliation -> :key ->> 'claimed_at' IS NULL AND reconciliation -> :key ->> 'next_retry_at' IS NULL", key: KEY)
        .where(<<~SQL, key: KEY, default_limit: Project::DEFAULT_SOURCE_CLOSURE_MAX_ATTEMPTS)
          COALESCE(reconciliation -> :key ->> 'automatic_recovery_attempt',
                   reconciliation -> :key ->> 'recovery_attempt', '0')::integer
            < COALESCE(projects.source_closure_automatic_max_attempts, :default_limit)
        SQL
    end

    def self.record_denial!(agent_run:, reason:)
      new(agent_run:).record_denial!(reason)
    end

    def initialize(agent_run:, category: nil, attempts: nil, now: Time.current, expected_recovery_attempt: nil,
      operator: AUTOMATIC_CLAIM, auto_retry: true, expected_retry_at: nil, revision_observation: nil, operator_revision: nil)
      @agent_run = agent_run
      @category = category
      @attempts = attempts
      @now = now
      @expected_recovery_attempt = expected_recovery_attempt
      @operator = operator
      @auto_retry = auto_retry
      @expected_retry_at = expected_retry_at
      @revision_observation = revision_observation
      @operator_revision = operator_revision
    end

    def park!
      agent_run.with_lock do
        agent_run.reload
        recovery = state.merge(
          "failed_step" => "assess_source_closure",
          "branch_name" => agent_run.branch_name,
          "commit_sha" => agent_run.result_commit_sha,
          "attempts" => attempts,
          "failure_category" => category,
          "claimed_at" => nil,
          "next_retry_at" => next_retry_at,
          "stop_reason" => stop_reason_for_parking
        )
        revision_observation = bounded_revision_observation
        recovery["revision_observation"] = revision_observation if revision_observation
        agent_run.update!(status: "waiting_recovery", reconciliation: agent_run.reconciliation.merge(KEY => recovery)) unless agent_run.finished?
      end
    end

    def claim!
      claimed = agent_run.with_lock do
        agent_run.reload
        next false unless agent_run.waiting_recovery? && claim_available?
        next false if @expected_recovery_attempt && state.fetch("recovery_attempt", 0).to_i != @expected_recovery_attempt
        next false if @expected_retry_at && state["next_retry_at"] != @expected_retry_at
        # A queued operator request authorizes exactly the head it observed.
        # Do not consume a budget or adopt a new head after the request.
        next false if @operator_revision && @operator_revision.fetch(:sha) != self.class.observed_revision(agent_run)
        next stop!(budget_exhausted_reason) unless budget_available?

        admission = SourceClosureRecoveryAdmission.call(agent_run:, operator: @operator, operator_claim: operator_claim?)
        next stop!(admission.reason) unless admission.allowed

        recovery = state.merge(
          "claimed_at" => now.iso8601,
          "recovery_attempt" => state.fetch("recovery_attempt", 0).to_i + 1,
          "automatic_recovery_attempt" => automatic_attempts,
          attempt_key => attempts_for_claim + 1,
          "stop_reason" => nil,
          "next_retry_at" => nil
        )
        recovery.merge!(authorized_revision_disposition || {})
        agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => recovery))
        true
      end
      claimed
    end

    # @spec PARTIAL-CLOSEOUT-073
    def record_revision_observation!
      observation = bounded_revision_observation
      return false unless observation

      agent_run.with_lock do
        agent_run.reload
        agent_run.update!(reconciliation: agent_run.reconciliation.merge(
          KEY => state.merge("revision_observation" => observation)
        ))
      end
      true
    end

    def record_assessment_request!
      agent_run.with_lock do
        agent_run.reload
        return false if state.empty?

        agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => state.merge(
          "assessment_request_count" => state.fetch("assessment_request_count", 0).to_i + 1,
          "last_assessment_request_at" => now.iso8601
        )))
        true
      end
    end

    # Retains a denied operator request's disposition on the original run so
    # the record, not only the request response, explains why it is blocked.
    # @spec PARTIAL-CLOSEOUT-066
    def record_denial!(reason)
      agent_run.with_lock do
        agent_run.reload
        return false unless agent_run.waiting_recovery? && claim_available?
        return false if reason.blank?

        agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => state.merge("stop_reason" => reason)))
        true
      end
    end

    # @spec PARTIAL-CLOSEOUT-066
    def operator_admission
      return denied_admission("not_waiting_recovery") unless agent_run.waiting_recovery?
      return denied_admission("operator_recovery_claimed") unless claim_available?
      return denied_admission(budget_exhausted_reason) unless budget_available?

      SourceClosureRecoveryAdmission.read_only(agent_run:, operator: @operator, operator_claim: true)
    end

    def claim_active? = !claim_available?

    # @spec PARTIAL-CLOSEOUT-061
    def resume_automatic!
      agent_run.with_lock do
        next false unless agent_run.waiting_recovery? && state["claimed_at"].blank? && state["next_retry_at"].blank?
        next false unless RESUMABLE_STOPS.include?(state["stop_reason"]) && budget_available?
        next false unless Llm::AnalyzePartialCloseout::RECOVERABLE_CATEGORIES.include?(state["failure_category"])
        next false unless SourceClosureRecoveryAdmission.read_only(agent_run:).allowed?

        retry_at = now.iso8601(6)
        job = SourceClosureRecoveryJob.perform_later(agent_run.id, expected_retry_at: retry_at)
        next false unless job && job.successfully_enqueued?

        agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => state.merge(
          "next_retry_at" => retry_at
        )))
        true
      end
    end

    # @spec AGENT-RETRY-020
    # A deadline alone is not proof that a worker still owns the retry.
    # Match the observed marker again under lock before invalidating it.
    def reconcile_overdue_schedule!
      return false unless overdue_schedule?

      agent_run.with_lock do
        next false unless agent_run.waiting_recovery? && state["next_retry_at"] == @expected_retry_at
        next false unless claim_available?
        next false if SourceClosureRecoveryJob.pending_for?(agent_run.id, @expected_retry_at)

        recovery = state.merge("next_retry_at" => nil, "claimed_at" => nil)
        if recovery["stop_reason"].blank? && Llm::AnalyzePartialCloseout::RECOVERABLE_CATEGORIES.include?(state["failure_category"])
          recovery["stop_reason"] = "automatic_recovery_delivery_missing"
        end
        agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => recovery))
        true
      end
    end

    def release_resumption!
      agent_run.with_lock do
        next unless agent_run.waiting_recovery? && state["claimed_at"].blank?
        next unless @expected_retry_at && state["next_retry_at"] == @expected_retry_at

        agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => state.merge("next_retry_at" => nil)))
      end
    end

    def release_claim!
      released = agent_run.with_lock do
        agent_run.reload
        return false unless state["recovery_attempt"].to_i == @attempts.to_i

        agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => state.merge("claimed_at" => nil)))
        true
      end
      released
    end

    private

    attr_reader :agent_run, :category, :now

    def state = agent_run.reconciliation.to_h.fetch(KEY, {})
    def attempts = @attempts || state.fetch("attempts", 0).to_i + 1

    def operator_claim? = @operator != AUTOMATIC_CLAIM

    def attempt_key = operator_claim? ? "operator_recovery_attempt" : "automatic_recovery_attempt"

    def configured_limits = @configured_limits ||= self.class.project_limits(agent_run)

    def maximum_attempts
      operator_claim? ? configured_limits.effective_source_closure_operator_max_attempts :
        configured_limits.effective_source_closure_automatic_max_attempts
    end

    def budget_available? = attempts_for_claim < maximum_attempts

    def attempts_for_claim
      return state.fetch(attempt_key, 0).to_i if operator_claim?

      automatic_attempts
    end

    def automatic_attempts
      return state.fetch("automatic_recovery_attempt").to_i if state.key?("automatic_recovery_attempt")

      state.fetch("recovery_attempt", 0).to_i
    end

    def next_retry_at
      return nil unless @auto_retry && automatic_attempts < configured_limits.effective_source_closure_automatic_max_attempts

      (now + RETRY_DELAY).iso8601
    end

    def stop!(reason)
      recovery = state.merge(
        "claimed_at" => nil,
        "next_retry_at" => nil,
        "stop_reason" => reason
      )
      recovery["automatic_recovery_attempt"] = automatic_attempts unless operator_claim?
      agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => recovery))
      false
    end

    def budget_exhausted_reason
      operator_claim? ? "operator_recovery_budget_exhausted" : "automatic_recovery_budget_exhausted"
    end

    def denied_admission(reason) = SourceClosureRecoveryAdmission.denied(reason)

    def stop_reason_for_parking
      return "automatic_recovery_budget_exhausted" if automatic_attempts >= configured_limits.effective_source_closure_automatic_max_attempts

      state["stop_reason"]
    end

    def overdue_schedule?
      return false if @expected_retry_at.blank?

      Time.iso8601(@expected_retry_at) <= now - RETRY_DELAY
    rescue ArgumentError, TypeError
      true
    end

    def claim_available?
      state["claimed_at"].blank? || Time.zone.parse(state.fetch("claimed_at")) <= now - RETRY_DELAY
    rescue ArgumentError
      true
    end

    def bounded_revision_observation
      return unless @revision_observation.is_a?(Hash)

      observation = @revision_observation.deep_symbolize_keys
      comparison = observation[:comparison]
      return unless comparison.in?(REVISION_COMPARISONS)

      {
        "expected_head_sha" => observation[:expected_head_sha].to_s.first(64),
        "observed_head_sha" => observation[:observed_head_sha].presence&.to_s&.first(64),
        "comparison" => comparison
      }
    end

    # Only an operator may continue from a moved head, and only the observed
    # revision it selected becomes the publication revision. Missing and
    # unavailable comparisons are never selectable.
    def authorized_revision_disposition
      return unless operator_claim?

      revision = self.class.observed_revision(agent_run)
      return unless revision

      {
        "publication_commit_sha" => revision,
        "revision_disposition" => {
          "action" => "continue_observed",
          "revision" => revision,
          "authorized_by_id" => @operator.id,
          "authorized_at" => now.iso8601
        }
      }
    end
  end
end
