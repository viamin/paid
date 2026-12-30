# frozen_string_literal: true

module Dashboard
  class EligibilityBreakdown
    CACHE_TTL = 15.seconds
    ProjectBreakdown = Struct.new(
      :project, :total_open, :eligible, :needs_input,
      :skip_label, :completed, :in_progress, :manual_review, :other_excluded,
      :queued, :active, :paused, :unseeded, :held_issues, :diagnostic_state,
      keyword_init: true
    )

    def self.call(...)
      new(...).call
    end

    def initialize(user:)
      @user = user
    end

    def call
      return [] if auto_pick_projects.empty?

      Rails.cache.fetch(cache_key, expires_in: CACHE_TTL) { build }
    end

    private

    attr_reader :user

    def build
      # One tier-feasibility resolver for the whole pass. Feasibility
      # depends only on the owner's runner configuration, so projects sharing an
      # owner share one resolution; resolving it per project would re-read the
      # same configuration once per repo (#4556).
      tier_feasibility = Runners::TierFeasibility.new
      projects = auto_pick_projects
      handoff_counts = handoff_counts_by_project(projects)
      eligible_by_project = projects.to_h do |project|
        scope = Automation::Strategies::AutoPick::DefaultCandidateSource.eligible_scope(project, tier_feasibility:)
        [ project.id, materialize_eligible_scope(scope) ]
      end
      candidates = eligible_by_project.values.map { |scope| Issue.where(id: scope) }.reduce(&:or)
      produced_work = ProducedWorkHolds.call(scope: candidates, projects:)
      inputs = projects.to_h do |project|
        [ project.id, breakdown_inputs(project, eligible: eligible_by_project.fetch(project.id), produced_work:) ]
      end
      excluded = inputs.values.map { |input| input.fetch(:excluded) }.reduce(&:or)
      held_issues = HeldWorkDetails.call(excluded:, projects:, produced_work:)
      projects.map do |project|
        breakdown_for(
          project,
          input: inputs.fetch(project.id),
          handoff_counts: handoff_counts,
          held_issues: held_issues.fetch(project.id, [])
        )
      end
    ensure
      drop_eligible_tables
    end

    # Preload everything the per-project gate and breakdown touch so a dashboard
    # with many auto-pick repos doesn't devolve into an N+1:
    #   - +account+ and +created_by+ feed +Issues::AutoPickProjectGate#effective_owner+
    #     (created_by is used directly; account backs the orphaned fallback).
    #   - +created_by.user_setting+ and +account.tenant_setting+ feed
    #     +#count_skip_labeled+ via +Project#effective_auto_pick_skip_labels+,
    #     which walks owner -> tenant when neither the project nor owner sets
    #     skip labels.
    def auto_pick_projects
      @auto_pick_projects ||= Project
        .includes(account: :tenant_setting, created_by: :user_setting)
        .where(
          account_id: user.account_id,
          created_by_id: visible_owner_ids,
          auto_pick_enabled: true,
          active: true
        )
        .select { |p| Issues::AutoPickProjectGate.call(p) || deliberately_paused?(p) }
    end

    # @spec OPERATOR-INBOX-002D QUEUE-HANDOFF-001 QUEUE-HANDOFF-002 QUEUE-HANDOFF-003 QUEUE-HANDOFF-005
    def breakdown_inputs(project, eligible:, produced_work:)
      open = Issue.where(project: project, github_state: "open", is_pull_request: false)
      eligible = eligible.where("eligible_issues.id NOT IN (?)", produced_work.keys) if produced_work.any?
      eligible_count = eligible.spawn.count
      excluded = open.where.not(id: eligible)
      row = excluded.pick(
        Arel.sql("COUNT(*)"),
        Arel.sql("COUNT(*) FILTER (WHERE paid_state = 'in_progress')"),
        Arel.sql("COUNT(*) FILTER (WHERE paid_state = 'completed')"),
        Arel.sql("COUNT(*) FILTER (WHERE paid_state IN ('new','planning','failed','analyzed'))")
      ) || [ 0, 0, 0, 0 ]
      { eligible_count:, excluded:, row: }
    end

    # PostgreSQL temporary tables keep a render's canonical eligible set on the
    # connection. This preserves one policy evaluation per project without
    # putting an unbounded list of IDs in Ruby or PostgreSQL bind parameters.
    def materialize_eligible_scope(scope)
      table_name = "dashboard_eligible_#{SecureRandom.hex(12)}"
      quoted_table_name = connection.quote_table_name(table_name)
      connection.execute("CREATE TEMPORARY TABLE #{quoted_table_name} AS #{scope.select(:id).to_sql}")
      eligible_table_names << table_name
      Issue.unscoped.from("#{quoted_table_name} AS eligible_issues").select("eligible_issues.id")
    end

    def drop_eligible_tables
      eligible_table_names.each do |table_name|
        connection.execute("DROP TABLE IF EXISTS #{connection.quote_table_name(table_name)}")
      end
    end

    def eligible_table_names
      @eligible_table_names ||= []
    end

    def connection
      @connection ||= Issue.connection
    end

    # @spec OPERATOR-INBOX-002D QUEUE-HANDOFF-001 QUEUE-HANDOFF-002 QUEUE-HANDOFF-003
    def breakdown_for(project, input:, handoff_counts:, held_issues:)
      eligible_count = input.fetch(:eligible_count)
      excluded = input.fetch(:excluded)
      excluded_total, in_progress, completed, analyzable = input.fetch(:row)

      needs_input = excluded.where(paid_state: "needs_input").count
      manual_review = excluded.where(paid_state: "manual_review").count
      skip_label = count_skip_labeled(excluded, analyzable, project)
      other = excluded_total - needs_input - in_progress - completed - manual_review - skip_label
      queued, active, paused = handoff_counts.fetch(project.id, [ 0, 0, 0 ])
      unseeded = eligible_count
      ProjectBreakdown.new(
        project: project,
        total_open: eligible_count + excluded_total,
        eligible: eligible_count,
        needs_input: needs_input, skip_label: skip_label,
        completed: completed, in_progress: in_progress,
        manual_review: manual_review,
        other_excluded: other,
        queued: queued,
        active: active,
        paused: paused,
        unseeded: unseeded,
        held_issues: held_issues,
        diagnostic_state: diagnostic_state(
          project:, unseeded:, queued:, active:, paused:, total_open: eligible_count + excluded_total
        )
      )
    end

    # Candidate eligibility is specific to open issues. Scheduler facts are
    # deliberately broader: the queue preview also shows manual and PR runs.
    def handoff_counts_by_project(projects)
      counts = AgentRun.where(project_id: projects, status: AgentRun::UNFINISHED_STATUSES)
        .group(:project_id, :status)
        .count

      projects.to_h do |project|
        queued = counts.fetch([ project.id, "queued" ], 0)
        paused = counts.fetch([ project.id, "paused" ], 0)
        active = (AgentRun::UNFINISHED_STATUSES - %w[queued paused]).sum { |status| counts.fetch([ project.id, status ], 0) }
        [ project.id, [ queued, active, paused ] ]
      end
    end

    # @spec QUEUE-HANDOFF-003
    def diagnostic_state(project:, unseeded:, queued:, active:, paused:, total_open:)
      return :paused if deliberately_paused?(project)
      return :paused if paused.positive?
      return :runnable_not_seeded if unseeded.positive?
      return :waiting if queued.positive?
      return :active_work if active.positive?
      return :held if total_open.positive?

      :idle
    end

    def deliberately_paused?(project)
      project.scheduler_paused? || project.quality_paused? || project.paused? || project.account.scheduler_paused?
    end

    def count_skip_labeled(excluded_scope, analyzable_count, project)
      return 0 if analyzable_count.zero?

      labels = project.effective_auto_pick_skip_labels
      return 0 if labels.empty?

      excluded_scope.where(paid_state: %w[new planning failed analyzed])
        .where(
          <<~SQL.squish,
            EXISTS (
              SELECT 1
              FROM jsonb_array_elements_text(issues.labels) AS label(value)
              WHERE LOWER(label.value) IN (?)
            )
          SQL
          labels.map(&:downcase)
        )
        .count
    end

    def visible_owner_ids
      owner_ids = [ user.id ]
      owner_ids << nil if AgentRun.orphaned_project_owner?(user)
      owner_ids
    end

    def cache_key
      "dashboard/eligibility_breakdown/#{user.account_id}/#{user.id}/" \
        "#{Dashboard::CacheVersion.current(user.account, scope: Dashboard::CacheVersion::LISTS_SCOPE)}"
    end
  end
end
