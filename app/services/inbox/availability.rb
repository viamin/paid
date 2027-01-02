# frozen_string_literal: true

module Inbox
  # Which Inbox kinds and projects currently have >=1 matching item, so the
  # filters dialog only offers selections that cannot yield an empty list.
  #
  # Unfiltered page renders supply their already-built entries. Filtered
  # renders share Inbox::Count's per-kind scopes (SQL counts/signal checks on
  # the same visibility rules every inbox lane uses) rather than
  # Inbox::Queue's full entry build, and caches the per-user matrix behind
  # the same Dashboard::CacheVersion key + short TTL the nav badge uses.
  # Detail-only and supplementary requests do not build availability.
  # @spec INBOX-FOUNDATION-010
  class Availability
    CACHE_TTL = 90.seconds
    ROLLOUT_PROBE_TTL = 30.seconds

    def self.call(...)
      new(...).call
    end

    def initialize(user:, project: nil, projects: nil, kind: nil, kinds: nil, entries: nil, kind_project_counts: {},
      scope: Inbox::Queue::ACTIONABLE_SCOPE)
      @user = user
      @projects = Array(projects || project).compact
      @kinds = Array(kinds || kind).map(&:to_s).intersection(Inbox::Queue::KINDS)
      @entries = entries
      @kind_project_counts = kind_project_counts
      @scope = Inbox::Queue::SCOPES.include?(scope.to_s) ? scope.to_s : Inbox::Queue::ACTIONABLE_SCOPE
    end

    def call
      self
    end

    # @spec INBOX-PHASE-RELEVANCE-005
    # Phase relevance and alternate scopes require the same scope-filtered
    # entries as the list. Personal removal only affects its own lanes.
    def governed?
      return false if @entries

      governed_project_ids.any? || scope != Inbox::Queue::ACTIONABLE_SCOPE
    end

    def governed_entries
      return @governed_entries ||= Inbox::Queue.call(user:, scope:) if @kind_project_counts.empty?

      @governed_entries ||= Inbox::Queue.call(
        user:, kinds: Inbox::Queue::KINDS - @kind_project_counts.keys, scope:
      )
    end

    # Kind => count, scoped to the active project filter (if any). Only
    # kinds with a positive count belong in the Type radio group.
    def kind_counts
      @kind_counts ||= Inbox::Queue::KINDS.index_with { |k| count_for_kind(k) }
    end

    def available_kinds
      Inbox::Queue::KINDS.select { |k| kind_counts[k].positive? }
    end

    # project_id => count, scoped to the active kind filter (if any). Only
    # projects with a positive count belong in the Project radio group.
    def project_counts
      @project_counts ||= projects_with_items.index_with { |project_record| count_for_project(project_record) }
        .transform_keys(&:id)
    end

    def available_projects
      projects_with_items.select { |project_record| project_counts[project_record.id].positive? }
    end

    # Unfiltered grand total, independent of the active kind/project filter —
    # used to tell "nothing anywhere" apart from "this combination is empty".
    def total_count
      @total_count ||= Inbox::Queue::KINDS.sum { |kind| count_for_kind(kind, projects: []) }
    end

    # Project ids with >=1 item of `entry_kind`, regardless of the active
    # filters — embedded in the view for client-side narrowing.
    def project_ids_for(entry_kind)
      matrix[entry_kind].keys
    end

    # Kinds with >=1 item in `project_record`, regardless of the active
    # filters — embedded in the view for client-side narrowing.
    def kinds_for(project_record)
      Inbox::Queue::KINDS.select { |k| matrix[k][project_record.id].to_i.positive? }
    end

    private

    attr_reader :kinds, :projects, :scope, :user

    def count_for_kind(entry_kind, projects: self.projects)
      per_project = matrix[entry_kind]
      if entry_kind == Inbox::Queue::DEPENDENCY_CYCLE_KIND
        ids = projects.map(&:id)
        return @cycles.size if ids.empty?

        return @cycles.count { |cycle| cycle.intersect?(ids) }
      end

      projects.any? ? projects.sum { |project| per_project[project.id].to_i } : per_project.values.sum
    end

    def count_for_project(project_record)
      if kinds.any?
        kinds.sum { |kind| matrix[kind][project_record.id].to_i }
      else
        Inbox::Queue::KINDS.sum { |k| matrix[k][project_record.id].to_i }
      end
    end

    def projects_with_items
      @projects_with_items ||= begin
        ids = kinds.any? ? kinds.flat_map { |kind| matrix[kind].keys }.uniq : matrix.values.flat_map(&:keys).uniq
        if @entries
          @entries.flat_map { |entry| projects_for(entry) }.uniq(&:id).select { |candidate| ids.include?(candidate.id) }
            .sort_by { |candidate| [ candidate.owner, candidate.repo ] }
        else
          Project.where(id: ids).order(:owner, :repo).to_a
        end
      end
    end

    # One unfiltered per-user matrix feeds every reader (kind_counts,
    # project_counts, total_count, project_ids_for, kinds_for), so it is the
    # single thing worth caching.
    def matrix
      # @spec OPERATOR-INBOX-016 @spec INBOX-PHASE-RELEVANCE-005
      if @entries
        return @matrix ||= matrix_from(@entries)
      end

      return @matrix ||= uncached_matrix.merge(@kind_project_counts) if @kind_project_counts.any?

      return @matrix if @matrix

      @matrix, @cycles = Rails.cache.fetch(cache_key, expires_in: CACHE_TTL) do
        [ uncached_matrix, @cycles ]
      end
      @matrix
    end

    def uncached_matrix
      return matrix_from(governed_entries) if governed?

      removed_kinds = InboxRemoval.active.where(user:).distinct.pluck(:entry_kind)
      # These two lanes already use the scoped queue.
      removed_kinds -= [ Inbox::Queue::DEPENDENCY_CYCLE_KIND, Inbox::Queue::FEATURE_DECISION_KIND ]
      Inbox::Queue::KINDS.index_with do |kind|
        if removed_kinds.include?(kind) && !@kind_project_counts.key?(kind)
          Inbox::Queue.call(user:, kind:).flat_map { |entry| entry_project_ids(entry) }.tally
        else
          count_by_project(kind)
        end
      end
    end

    def matrix_from(entries)
      @cycles = entries.select(&:dependency_cycle?).map { |entry| entry.record.project_ids }
      Inbox::Queue::KINDS.index_with do |entry_kind|
        entries.select { |entry| entry.kind == entry_kind }.flat_map { |entry| entry_project_ids(entry) }.tally
      end
    end

    def entry_project_ids(entry)
      return entry.record.project_ids if entry.kind == Inbox::Queue::DEPENDENCY_CYCLE_KIND

      [ entry.project&.id ].compact
    end

    def projects_for(entry)
      return entry.record.issues.map(&:project) if entry.kind == Inbox::Queue::DEPENDENCY_CYCLE_KIND

      [ entry.project ].compact
    end

    def governed_project_ids
      @governed_project_ids ||= Rails.cache.fetch(
        "inbox/availability/governed/#{user.id}", expires_in: ROLLOUT_PROBE_TTL
      ) do
        Automation::RolloutGuard.enabled_project_ids(visible_project_ids).sort
      end
    end

    def count_by_project(entry_kind)
      case entry_kind
      when Inbox::Queue::CLARIFYING_QUESTIONS_KIND then needs_input_by_project
      when Inbox::Queue::PLAN_REVIEW_KIND then plan_review_by_project
      when Inbox::Queue::MERGE_APPROVAL_KIND then merge_approval_by_project
      when Inbox::Queue::ACTION_REQUIRED_KIND then action_required_by_project
      when Inbox::Queue::ESCALATED_PR_KIND then escalated_pr_by_project
      when Inbox::Queue::MANUAL_REVIEW_KIND then manual_review_by_project
      when Inbox::Queue::INTENT_CONFORMANCE_KIND then intent_conformance_by_project
      when Inbox::Queue::FEATURE_DECISION_KIND then feature_decision_by_project
      when Inbox::Queue::RETRY_LIMITED_KIND then retry_limited_by_project
      when Inbox::Queue::CHANGE_INTENT_DRAFT_KIND then change_intent_draft_by_project
      when Inbox::Queue::PARTIAL_CLOSEOUT_KIND then partial_closeout_by_project
      when Inbox::Queue::TEST_REVIEW_PENDING_KIND then test_review_pending_by_project
      when Inbox::Queue::PROJECT_SETUP_PENDING_KIND then project_setup_pending_by_project
      when Inbox::Queue::TRACEABILITY_GAP_KIND then traceability_gap_by_project
      when Inbox::Queue::LAYERED_VERIFICATION_FINDING_KIND then layered_verification_finding_by_project
      when Inbox::Queue::DEPENDENCY_CYCLE_KIND then dependency_cycle_by_project
      end
    end

    def dependency_cycle_by_project
      @cycles = Inbox::Queue.call(user:, kind: Inbox::Queue::DEPENDENCY_CYCLE_KIND).map { |entry| entry.record.project_ids }
      @cycles.flatten.tally
    end

    def needs_input_by_project
      return {} if visible_project_ids.empty?

      Issue.where(project_id: visible_project_ids, paid_state: "needs_input", github_state: "open")
        .select(:id, :project_id, :body, :needs_input_questions)
        .find_each
        .filter_map { |issue| issue.project_id if Inbox::Queue.questions_for(issue).any? }
        .tally
    end

    def plan_review_by_project
      PlanReviewPolicy::Scope.new(user, DecompositionDecision).resolve
        .open_plan_reviews.group(:project_id).count
    end

    def merge_approval_by_project
      return {} if visible_project_ids.empty?

      Inbox::MergeApproval.for_issues(Inbox::MergeApproval.candidates(visible_project_ids))
        .map(&:issue).group_by(&:project_id)
        .transform_values(&:count)
    end

    def action_required_by_project
      notifications = NotificationPolicy::Scope.new(user, Notification).resolve.active.blocking
        .includes(:subject).to_a
      Notification.preload_resolved_projects(notifications)
      preload_runner_users(notifications)

      notifications.filter_map { |notification| project_for(notification)&.id }
        .tally
    end

    def escalated_pr_by_project
      return {} if visible_project_ids.empty?

      Issue.where(project_id: visible_project_ids, is_pull_request: true, github_state: "open", pr_review_phase: "escalated")
        .group(:project_id).count
    end

    def manual_review_by_project
      return {} if visible_project_ids.empty?

      Issue.where(project_id: visible_project_ids, paid_state: "manual_review", github_state: "open")
        .group(:project_id).count
    end

    def intent_conformance_by_project
      return {} if visible_project_ids.empty?

      Inbox::IntentConformance.candidates(visible_project_ids)
        .select { |issue| Inbox::IntentConformance.call(issue).present? }
        .group_by(&:project_id)
        .transform_values(&:count)
    end

    def feature_decision_by_project
      Inbox::Queue.call(user: user, kind: Inbox::Queue::FEATURE_DECISION_KIND)
        .group_by { |entry| entry.project.id }
        .transform_values(&:size)
    end

    def retry_limited_by_project
      return {} if visible_project_ids.empty?

      Issue.where(project_id: visible_project_ids, github_state: "open")
        .where.not(runner_retry_abandoned_at: nil)
        .group(:project_id).count
    end

    def change_intent_draft_by_project
      ChangeIntentPolicy::Scope.new(user, ChangeIntent).resolve
        .pending_review.group(:project_id).count
    end

    def partial_closeout_by_project
      return {} if visible_project_ids.empty?

      projects = Project.where(id: visible_project_ids)
        .includes(account: :tenant_setting, created_by: :user_setting).to_a
      Issues::StalledCloseoutProjection.read(projects)
        .map { |pair| pair.issue.project_id }
        .tally
    end

    def test_review_pending_by_project
      return {} if visible_project_ids.empty?

      Inbox::Queue.test_review_pending_issues(visible_project_ids).group(:project_id).count
    end

    # @spec PROJECT-READINESS-005
    def project_setup_pending_by_project
      Project.where(id: visible_project_ids).select(&:readiness_blocked?).to_h { |project| [ project.id, 1 ] }
    end

    # @spec DESIGN-RECONCILIATION-001 @spec OPERATOR-INBOX-020
    def traceability_gap_by_project
      return {} if visible_project_ids.empty?

      DesignArtifactFinding.actionable_findings.where(project_id: visible_project_ids).group(:project_id).count
    end

    # @spec LAYERED-VERIFY-015
    def layered_verification_finding_by_project
      LayeredVerificationFinding.where(project_id: visible_project_ids, status: %w[open deferred])
        .group(:project_id).count
    end

    def preload_runner_users(notifications)
      runners = notifications.filter_map(&:subject).select { |subject| subject.is_a?(Runner) }
      ActiveRecord::Associations::Preloader.new(records: runners, associations: :user).call
    end

    def project_for(notification)
      return runner_projects_by_user_id[notification.subject.user_id]&.first if notification.subject.is_a?(Runner)

      notification.resolved_project
    end

    def runner_projects_by_user_id
      @runner_projects_by_user_id ||= Project
        .where(account_id: user.account_id, created_by_id: visible_owner_ids, active: true)
        .group_by(&:created_by_id)
    end

    def visible_project_ids
      @visible_project_ids ||= Project
        .where(account_id: user.account_id, created_by_id: visible_owner_ids, active: true)
        .pluck(:id)
    end

    def visible_owner_ids
      owner_ids = [ user.id ]
      owner_ids << nil if AgentRun.orphaned_project_owner?(user)
      owner_ids
    end

    def cache_key
      "inbox/availability/v2/#{user.account_id}/#{user.id}/#{scope}/#{Dashboard::CacheVersion.current(user.account, scope: Dashboard::CacheVersion::INBOX_SCOPE)}/#{governed_project_ids.join("-")}"
    end
  end
end
