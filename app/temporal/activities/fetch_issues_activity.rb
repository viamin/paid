# frozen_string_literal: true

module Activities
  # Fetches open issues from GitHub for a project and syncs them to the local database.
  #
  # Returns a list of synced issue summaries for downstream processing.
  # Handles rate limiting by re-raising as a retryable Temporal error.
  # @spec GITHUB-SYNC-001
  # @spec GITHUB-SYNC-008
  class FetchIssuesActivity < BaseActivity
    DEFAULT_PER_PAGE = 100
    DEFAULT_RELATIONSHIP_PARSE_ISSUE_LIMIT = 100
    DEFAULT_RELATIONSHIP_PARSE_BUDGET_SECONDS = 30
    ORPHANED_NEEDS_INPUT_LABEL_BATCH_SIZE = 100
    ISSUE_RECONCILIATION_INTERVAL = 1.hour
    PAID_ESCALATED_LABEL = Issue::ESCALATED_LABEL

    def execute(input)
      # Per-execute memoization caches for the PR-number lookups below.
      # Temporal workers build activity instances once and invoke execute on
      # the same instance for every task, so a memo without a reset would
      # outlive the pass and a later task could see the previous project's
      # PR numbers.
      @design_pull_requests = nil
      @bootstrap_readiness_pr_numbers = nil

      project_id = input[:project_id]
      github_state = unavailable_github_state

      project = Project.find_by(id: project_id)
      return { issues: [], project_id: project_id, project_missing: true } unless project

      github_state ||= unavailable_github_state(project.github_health_endpoint)
      if github_state
        log_github_unavailable(project_id, github_state)
        return { issues: [], project_id: project_id, github_circuit_open: true }
      end

      client = project.client
      incremental = project.last_issue_sync_at.present?
      eager_queue_enabled = incremental && Issues::AutoPickProjectGate.call(project)
      sync_started_at = Time.current

      heartbeat("fetch_issues.github_list", project_id: project_id, incremental: incremental)
      fetched_github_issues, truncated = fetch_all_issues(client, project.issue_target_repository, since: project.last_issue_sync_at)
      github_issues = fetched_github_issues.select { |github_issue| trusted_github_issue?(project, github_issue) }

      synced_issues = nil
      sync_changed = false
      closed_count = 0
      stale_pr_count = nil
      stale_issue_count = nil
      enhance_issue_rechecks = []
      eligible_issues = []

      Project.suppress_broadcasts do
        synced_issues = github_issues.each_with_index.map do |gi, index|
          heartbeat("fetch_issues.sync_issue", project_id: project.id, github_issue_id: gi.id, index: index, total: github_issues.size)
          sync_issue(project, gi, client:, eager_queue_enabled: eager_queue_enabled, eligible_issues: eligible_issues)
        end
        sync_changed = synced_issues.any? { |issue_data| issue_data[:changed] }
        authoritatively_synced_issue_ids = synced_issues.filter_map { |issue_data| issue_data[:id] if issue_data[:trusted] }
        relationship_changes = parse_issue_relationships(project, synced_issues)
        sync_changed = relationship_changes || sync_changed

        # @spec GITHUB-SYNC-022
        prerequisite_merges = Issues::ReconcilePrerequisiteMerges.call(project:, client:) do |target|
          heartbeat("fetch_issues.prerequisite_merge", project_id: project.id, issue_id: target.id)
        end
        sync_changed = prerequisite_merges.positive? || sync_changed

        enhance_issue_result = detect_enhance_issue_rechecks(project, synced_issues)
        enhance_issue_rechecks = enhance_issue_result[:rechecks]
        sync_changed = enhance_issue_result[:changed] || sync_changed

        needs_input_changed = detect_needs_input_label_removals(
          project,
          synced_issues,
          ignored_issue_ids: enhance_issue_result[:handled_issue_ids]
        )
        sync_changed = needs_input_changed || sync_changed

        manually_added_needs_input_changed = detect_needs_input_label_additions(
          project,
          synced_issues,
          client: client
        )
        sync_changed = manually_added_needs_input_changed || sync_changed

        orphaned_needs_input_changed = repair_orphaned_needs_input_labels(project, client: client)
        sync_changed = orphaned_needs_input_changed || sync_changed

        invalid_needs_input_changed = repair_questionless_needs_input(
          project,
          synced_issues,
          client: client,
          ignored_issue_ids: enhance_issue_result[:handled_issue_ids]
        )
        sync_changed = invalid_needs_input_changed || sync_changed

        needs_input_state_changed = repair_needs_input_state_drift(
          project,
          ignored_issue_ids: enhance_issue_result[:handled_issue_ids]
        )
        sync_changed = needs_input_state_changed || sync_changed

        paused_changed = sync_paused_state(project, synced_issues)
        sync_changed = paused_changed || sync_changed

        closed_count = close_stale_issues(project, github_issues, truncated: truncated, incremental: incremental)
        sync_changed = closed_count.positive? || sync_changed

        retired_untrusted_count = retire_untrusted_upstream_issues(project)
        sync_changed = retired_untrusted_count.positive? || sync_changed

        if incremental && !truncated
          stale_pr_result = reconcile_open_pull_requests(project, client)
          stale_pr_count = stale_pr_result[:closed_count]
          sync_changed = stale_pr_result[:changed] || sync_changed

          stale_issue_result = reconcile_open_issues(
            project,
            client,
            eager_queue_enabled: eager_queue_enabled,
            eligible_issues: eligible_issues,
            open_pull_request_numbers: stale_pr_result[:open_pull_request_numbers]
          )
          stale_issue_count = stale_issue_result[:closed_count]
          sync_changed = stale_issue_result[:changed] || sync_changed
          authoritatively_synced_issue_ids.concat(Array(stale_issue_result[:authoritatively_synced_issue_ids]))
          sync_changed = repair_questionless_needs_input(
            project,
            stale_issue_result[:synced_issues],
            client: client
          ) || sync_changed
        end

        confirmation_outcomes = PartialCloseouts::ConfirmSync.call(
          project:,
          synced_issue_ids: authoritatively_synced_issue_ids.uniq
        )
        sync_changed = confirmation_outcomes.any? || sync_changed

        completed_state_changed = repair_completed_open_issues(project, client)
        sync_changed = completed_state_changed || sync_changed

        seed_eligible_issues(project, eligible_issues, incremental: incremental)
      end

      if sync_changed
        project.broadcast_project_show_refresh
      end

      if truncated && incremental
        latest_updated = fetched_github_issues.filter_map(&:updated_at).max
        if latest_updated
          inclusive_cursor = latest_updated - 1.second
          new_watermark = if inclusive_cursor <= project.last_issue_sync_at
            latest_updated
          else
            inclusive_cursor
          end
          project.touch_last_issue_sync_at(new_watermark)
        end
      elsif !truncated
        project.touch_last_issue_sync_at(sync_started_at - 1.second)
      end

      recheck_issue_ids = enhance_issue_rechecks.map { |recheck| recheck[:issue_id] }.to_set
      open_issues = synced_issues.reject do |si|
        si[:github_state] == "closed" ||
          recheck_issue_ids.include?(si[:id]) ||
          enhance_issue_needs_input?(project, si)
      end

      if incremental && !truncated
        fetched_ids = open_issues.map { |si| si[:id] }.to_set
        rescannable = project.issues
          .where(github_state: "open", paid_state: %w[new needs_input recommend_close analyzed])
          .where.not("labels @> ?::jsonb", [ project.enhance_issue_needs_input_label_name ].to_json)
          .where.not(id: fetched_ids.to_a)
          .limit(200)
          .pluck(:id, :github_number, :github_state)

        rescannable.each_with_index do |(id, github_number, github_state), index|
          heartbeat("fetch_issues.add_rescannable", project_id: project.id, issue_id: id, index: index, total: rescannable.size)
          open_issues << { id: id, github_number: github_number, labels: [],
                           github_state: github_state, rescan: true }
        end
      end

      logger.info(
        message: "github_sync.fetch_issues",
        project_id: project.id,
        issue_count: synced_issues.size,
        closed_count: closed_count,
        stale_pr_count: stale_pr_count || 0,
        stale_issue_count: stale_issue_count || 0,
        incremental: incremental,
        enhance_issue_recheck_count: enhance_issue_rechecks.size,
        rescan_count: incremental ? open_issues.count { |si| si[:rescan] } : 0
      )

      { issues: open_issues, project_id: project_id, enhance_issue_rechecks: enhance_issue_rechecks }
    rescue GithubClient::RateLimitError => e
      raise Temporalio::Error::ApplicationError.new(
        e.message,
        type: "RateLimit"
      )
    end

    def unavailable_github_state(endpoint = GithubHealthState::DEFAULT_ENDPOINT)
      state = GithubHealthState.find_by(endpoint: endpoint)
      return unless state

      state.check_circuit_recovery!
      state if state.unavailable?
    end

    def log_github_unavailable(project_id, github_state)
      logger.info(
        message: "fetch_issues.skipped_github_unavailable",
        project_id: project_id,
        reason: github_state.rate_limited? ? "rate_limited" : "circuit_open",
        available_at: github_state.rate_limited_until&.iso8601
      )
    end

    private

    DEFAULT_MAX_PAGES = 10

    # Fetches all open GitHub issues and pull requests for visibility.
    # Trigger eligibility is decided later by DetectLabelsActivity.
    #
    # Full fetches sort descending (newest-updated first) so that
    # newly-labeled issues appear first even when the page cap is reached.
    #
    # Incremental fetches sort ascending (oldest-updated first) so that
    # a truncated result set still makes forward progress — the watermark
    # can be advanced to the latest `updated_at` among the fetched issues
    # instead of stalling at the same `since` window indefinitely.
    #
    # Returns [issues, truncated] where truncated is true if the
    # DEFAULT_MAX_PAGES cap was reached before all pages were fetched.
    def fetch_all_issues(client, repo_full_name, since: nil)
      direction = since ? :asc : :desc
      fetch_issues_for_label(client, repo_full_name, nil, sort: :updated, direction: direction, since: since)
    end

    # Returns [issues, truncated] where truncated is true when the
    # DEFAULT_MAX_PAGES cap was reached before all pages were fetched.
    def fetch_issues_for_label(client, repo_full_name, label, sort: nil, direction: nil, since: nil)
      issues = []
      page = 1
      truncated = false

      loop do
        heartbeat("fetch_issues.page", repo: repo_full_name, label: label, page: page, since: since&.iso8601)
        opts = {
          labels: label ? [ label ] : nil,
          state: "open",
          per_page: DEFAULT_PER_PAGE,
          page: page
        }
        opts[:sort] = sort if sort
        opts[:direction] = direction if direction
        if since
          opts[:since] = since.iso8601
          # Incremental fetches must request all states so that issues closed
          # on GitHub since the last sync are captured and their local
          # github_state is updated via sync_issue.
          opts[:state] = "all"
        end

        page_issues = client.issues(repo_full_name, **opts)

        break if page_issues.empty?

        issues.concat(page_issues)
        break if page_issues.size < DEFAULT_PER_PAGE

        page += 1

        if page > DEFAULT_MAX_PAGES
          # Probe the next page to distinguish a genuinely truncated result set
          # from one that exactly fills DEFAULT_MAX_PAGES * DEFAULT_PER_PAGE.
          # Without this check a false truncation prevents the watermark from
          # ever advancing, causing the same window to be re-fetched indefinitely.
          #
          # Only probe during incremental fetches where false truncation matters
          # for watermark advancement. For full fetches, false truncation just
          # means stale-closure is conservatively skipped — already safe — so
          # skip the extra API call to avoid unnecessary rate-limit pressure.
          if since
            # `page` was already incremented to DEFAULT_MAX_PAGES + 1 on
            # line above, so this probes the next page beyond the cap.
            probe_opts = opts.merge(page: page)
            truncated = client.issues(repo_full_name, **probe_opts).any?
          else
            truncated = true
          end

          if truncated
            logger.warn(
              message: "github_sync.fetch_issues_page_limit",
              repo: repo_full_name,
              label: label,
              fetched_count: issues.size,
              max_pages: DEFAULT_MAX_PAGES
            )
          end
          break
        end
      end

      [ issues, truncated ]
    end

    def sync_issue(project, github_issue, client: nil, eager_queue_enabled: false, eligible_issues: nil)
      creator_login = github_issue.user&.login || "unknown"
      trusted = project.upstream_pr_target? ? project.trusted_upstream_issue_author?(creator_login) : project.trusted_github_author?(creator_login)
      existing_issue = project.issues.find_by(github_issue_id: github_issue.id)
      previous_labels = Array(existing_issue&.labels)
      rounds_before_reset = existing_issue&.enhance_issue_rounds.to_i
      body_before_upsert = existing_issue&.body

      unless trusted
        if project.upstream_pr_target?
          logger.info(
            message: "github_sync.untrusted_upstream_issue_skipped",
            project_id: project.id,
            github_number: github_issue.number,
            creator: creator_login
          )
        else
          logger.warn(
            message: "github_sync.untrusted_issue_skipped",
            project_id: project.id,
            github_number: github_issue.number,
            creator: creator_login
          )
        end
        return { github_number: github_issue.number, github_state: github_issue.state, trusted: false, skipped: true, changed: false } if project.upstream_pr_target?

      end

      github_pull_request = fetch_pull_request_for_sync(client, project, github_issue)
      issue = Issues::UpsertFromGithub.call(
        project: project,
        github_issue: github_issue,
        github_pull_request: github_pull_request,
        design_pull_request: design_pull_request_for(project, github_issue),
        body: trusted ? github_issue.body : nil
      )
      observe_closeout_merge(issue, github_pull_request)
      upsert_changed = issue.previous_changes.present?
      # Detect the body edit by comparing across the upsert, not via the
      # instance's change tracking: Issues::UpsertFromGithub can perform a
      # later save on the same instance (maybe_clear_recommend_close), which
      # would otherwise mask a body change with that save's changes.
      body_changed_in_upsert = issue.body != body_before_upsert
      rounds_reset = reset_enhancement_rounds_on_trusted_body_edit!(
        issue, trusted: trusted, rounds_before_reset: rounds_before_reset, body_changed: body_changed_in_upsert
      )
      added_labels = issue.labels - previous_labels
      if (added_labels & project.needs_input_labels).any?
        issue.update!(orphaned_needs_input_label_evaluated_at: nil)
      end
      collect_eligible_issue(project, issue, eligible_issues) if eager_queue_enabled

      { id: issue.id, github_number: issue.github_number, labels: issue.labels,
        github_state: issue.github_state, trusted: trusted, removed_labels: previous_labels - issue.labels,
        added_labels: added_labels, changed: upsert_changed || rounds_reset }
    end

    def fetch_pull_request_for_sync(client, project, github_issue)
      closed_pr = github_issue.state == "closed" && github_issue.respond_to?(:pull_request) &&
        github_issue.pull_request && project.staged_closeout_enrollment.present?
      return unless client && (closed_pr || design_pull_request?(project, github_issue) || bootstrap_readiness_pull_request?(project, github_issue))

      client.pull_request(project.issue_target_repository, github_issue.number)
    end

    # @spec STAGED-CLOSEOUT-ADOPTION-010
    def observe_closeout_merge(issue, github_pull_request)
      return unless github_pull_request && (github_pull_request.merged_at.present? || github_pull_request.merged == true)

      issue.update!(pr_review_phase: "merged") unless issue.pr_review_phase == "merged"
      merge_sha = github_pull_request.merge_commit_sha if github_pull_request.respond_to?(:merge_commit_sha)
      CloseoutVerifications::ObserveMerge.call(source_pr: issue, merge_commit_sha: merge_sha)
    end

    # @spec FEATURE-APPROVAL-025
    def design_pull_request?(project, github_issue)
      return false unless github_issue.respond_to?(:pull_request) && github_issue.pull_request

      design_pull_requests(project).key?(github_issue.number)
    end

    # @spec PROJECT-READINESS-007 — the bootstrap PR must be re-fetched during
    # sync so Issues::UpsertFromGithub can detect its merged state and enqueue
    # the next readiness evaluation against the merged target branch.
    def bootstrap_readiness_pull_request?(project, github_issue)
      return false unless github_issue.respond_to?(:pull_request) && github_issue.pull_request

      bootstrap_readiness_pr_numbers(project).include?(github_issue.number)
    end

    # @spec FEATURE-APPROVAL-025
    # Feature-intent design PRs for this project, keyed by PR number. Loading
    # the records once both makes membership checks O(1) and lets the upsert
    # reconcile a known design PR without a second lookup for every PR.
    def design_pull_requests(project)
      @design_pull_requests ||= FeatureIntentDesignPr.joins(:feature_intent)
        .where(feature_intents: { project_id: project.id })
        .includes(:feature_intent)
        .index_by(&:pull_request_number)
    end

    def design_pull_request_for(project, github_issue)
      return unless github_issue.respond_to?(:pull_request) && github_issue.pull_request

      design_pull_requests(project)[github_issue.number]
    end

    # @spec PROJECT-READINESS-007
    # Pull request numbers for `bootstrap_readiness` agent runs in this
    # project. Loaded once per execute so sync_issue can test membership
    # in O(1) instead of issuing a fresh `agent_runs.exists?` query per
    # non-design PR.
    def bootstrap_readiness_pr_numbers(project)
      @bootstrap_readiness_pr_numbers ||= project.agent_runs
        .where(goal: "bootstrap_readiness")
        .where.not(pull_request_number: nil)
        .pluck(:pull_request_number)
        .to_set
    end

    # The issue author is a hard trust boundary in upstream mode: do not keep
    # even metadata for arbitrary public issues. Own-repository projects retain
    # their existing behavior, which stores untrusted issues with no body so
    # their content cannot reach a prompt.
    # @spec UPSTREAM-ISSUE-002
    def trusted_github_issue?(project, github_issue)
      return true unless project.upstream_pr_target?
      return true if project.trusted_upstream_issue_author?(github_issue.user&.login)

      logger.info(
        message: "github_sync.untrusted_upstream_issue_skipped",
        project_id: project.id,
        github_number: github_issue.number,
        creator: github_issue.user&.login || "unknown"
      )
      false
    end

    # Trust revocation must also retire what was previously persisted: the
    # fetch filter above only stops new writes, incremental syncs skip stale
    # closure, and the rescan fallback below re-queues every locally open
    # record — so without this pass a revoked author's records would stay
    # displayed and keep reaching auto-pick and LLM prompts. Runs on every
    # sync so a retirement can never be missed by a change-detection gap.
    # @spec UPSTREAM-ISSUE-007
    def retire_untrusted_upstream_issues(project)
      return 0 unless project.upstream_pr_target?

      untrusted_logins = untrusted_open_creator_logins(project)
      return 0 if untrusted_logins.empty?

      retired_count = project.issues
        .where(github_state: "open", source: Issue::GITHUB_SOURCE, github_creator_login: untrusted_logins)
        .update_all(github_state: "closed", updated_at: Time.current)
      return 0 if retired_count.zero?

      logger.info(
        message: "github_sync.untrusted_upstream_issues_retired",
        project_id: project.id,
        count: retired_count,
        creators: untrusted_logins.sort
      )
      retired_count
    end

    def untrusted_open_creator_logins(project)
      project.issues
        .where(github_state: "open", source: Issue::GITHUB_SOURCE)
        .distinct
        .pluck(:github_creator_login)
        # Rows without a creator login were not persisted by the upstream
        # poller (legacy or webhook-side fork records), so they are outside
        # this retirement pass: it only retires records previously persisted
        # for a now-untrusted author.
        .compact_blank
        .reject { |login| project.trusted_upstream_issue_author?(login) }
    end

    # @spec ISSUE-ENHANCEMENT-016
    # Resets the enhancement round counter when a trusted collaborator's
    # edit changed the issue body, mirroring the human-input resets already
    # applied on a clarifying-question answer
    # (ClarifyingQuestions::ClearNeedsInput) and on a manual needs-input
    # label removal (detect_needs_input_label_removals below) — the round
    # cap is meant to bound unproductive automatic re-evaluation, not rounds
    # where genuinely fresh human context just arrived (#3849). `trusted`
    # reflects the issue's current author trust, the only signal available
    # here without an extra GitHub API call to attribute the edit itself.
    # `body_changed` comes from the caller's before/after comparison across
    # the upsert — `saved_change_to_body?` only reflects the most recent
    # save, which a recommend-close reset inside the upsert can replace.
    def reset_enhancement_rounds_on_trusted_body_edit!(issue, trusted:, rounds_before_reset:, body_changed:)
      return false unless trusted
      return false unless rounds_before_reset.positive?
      return false unless body_changed

      issue.with_lock do
        issue.update!(enhance_issue_rounds: 0) if issue.enhance_issue_rounds.positive?
      end
      logger.info(
        message: "github_sync.enhance_issue_rounds_reset_on_body_edit",
        project_id: issue.project_id,
        issue_id: issue.id,
        issue_number: issue.github_number,
        enhance_issue_rounds_before: rounds_before_reset
      )
      true
    end

    def collect_eligible_issue(project, issue, eligible_issues)
      return unless project.auto_pick_enabled?
      return unless issue.github_state == "open"
      return if issue.is_pull_request?

      eligible_issues << issue
    end

    def seed_eligible_issues(project, eligible_issues, incremental:) # @spec EAGER-QUEUE-004
      if incremental
        eligible_issues.each_with_index do |issue, index|
          heartbeat(
            "fetch_issues.seed_eligible",
            project_id: project.id,
            issue_id: issue.respond_to?(:id) ? issue.id : nil,
            index: index,
            total: eligible_issues.size
          )
          Issues::EnqueueEligible.call(issue, project: project, skip_project_gate: true)
        end
      else
        Issues::BulkEnqueueEligible.call(project: project)
      end
    rescue => e
      logger.error(
        message: "github_sync.seed_eligible_failed",
        project_id: project.id,
        incremental: incremental,
        error: e.message
      )
    end

    # @spec ISSUE-ENHANCEMENT-009
    def detect_enhance_issue_rechecks(project, synced_issues)
      label = project.enhance_issue_needs_input_label_name
      changed = false
      handled_issue_ids = []

      rechecks = synced_issues.filter_map do |issue_data|
        next unless Array(issue_data[:removed_labels]).include?(label)

        issue = project.issues.find(issue_data[:id])
        next if issue.github_state == "closed" || issue.paid_state != "needs_input"

        handled_issue_ids << issue.id
        changed = true
        if effective_skip_label_hold?(project, issue)
          park_held_enhancement_issue(project, issue)
          next
        end

        enqueue_enhance_issue_recheck(project, issue)
      end

      { rechecks: rechecks, changed: changed, handled_issue_ids: handled_issue_ids }
    end

    def enhance_issue_needs_input?(project, issue_data)
      Array(issue_data[:labels]).include?(project.enhance_issue_needs_input_label_name)
    end

    def effective_skip_label_hold?(project, issue)
      Automation::Strategies::AutoPick::DefaultCandidateSource
        .effective_skip_label_hold?(project, issue.id)
    end

    # Removing a clarification label is not authorization to override an
    # effective execution hold. Move the stale Inbox item out of needs_input
    # without consuming the next enhancement round; the normal eligibility
    # triggers will reconsider it after the hold is released.
    # @spec ISSUE-ENHANCEMENT-018 LABEL-CONTROL-008
    def park_held_enhancement_issue(project, issue)
      issue.with_lock { issue.update!(paid_state: "new") if issue.paid_state == "needs_input" }

      logger.info(
        message: "github_sync.enhance_issue_recheck_held",
        project_id: project.id,
        issue_id: issue.id,
        issue_number: issue.github_number
      )
    end

    # @spec ISSUE-ENHANCEMENT-014 ISSUE-ENHANCEMENT-018
    # A recheck is only ever triggered by the needs-input label being
    # removed, which is itself the meaningful human signal that resets the
    # enhancement round budget (#3842). Reset the counter while enqueueing
    # the re-evaluation — matching ClearNeedsInput and
    # detect_needs_input_label_removals — so the recheck run consumes the
    # first round of a fresh budget and a subsequent insufficient verdict
    # lands in needs_input instead of tripping the cap into manual_review.
    # Paid-initiated label removals never reach here: they flip paid_state
    # away from needs_input before the sync can observe the removal.
    def enqueue_enhance_issue_recheck(project, issue)
      rounds_before_reset = issue.enhance_issue_rounds

      issue.with_lock do
        attrs = { paid_state: "in_progress" }
        attrs[:enhance_issue_rounds] = 0 if issue.enhance_issue_rounds.to_i.positive?
        issue.update!(attrs)
      end

      logger.info(
        message: "agent_execution.enhance_issue_recheck_requested",
        project_id: project.id,
        issue_id: issue.id,
        issue_number: issue.github_number,
        enhance_issue_rounds: issue.enhance_issue_rounds,
        enhance_issue_rounds_reset_from: rounds_before_reset
      )

      { issue_id: issue.id, issue_number: issue.github_number, enhance_issue_rounds: issue.enhance_issue_rounds }
    end

    def detect_needs_input_label_removals(project, synced_issues, ignored_issue_ids: [])
      needs_input_label = project.label_for_stage("needs_input") ||
        Activities::HandleNoOutputIssueRunActivity::PAID_NEEDS_INPUT_LABEL
      ignored_issue_ids = ignored_issue_ids.to_set
      changed = false

      synced_issues.each_with_index do |issue_data, index|
        heartbeat("fetch_issues.needs_input_removal", project_id: project.id, issue_id: issue_data[:id], index: index, total: synced_issues.size)
        next if ignored_issue_ids.include?(issue_data[:id])
        next unless Array(issue_data[:removed_labels]).include?(needs_input_label)

        issue = project.issues.find(issue_data[:id])
        next if issue.github_state == "closed" || issue.paid_state != "needs_input"

        # Removing the needs-input label is meaningful human signal — the
        # operator has either answered in-thread, edited the body, or otherwise
        # indicated the issue is actionable. Reset the enhancement round
        # counter so a later regression doesn't inherit an exhausted automatic
        # budget (#3842).
        rounds_before_reset = issue.enhance_issue_rounds
        attrs = { paid_state: "new" }
        attrs[:enhance_issue_rounds] = 0 if rounds_before_reset.to_i.positive?
        issue.update!(attrs)
        changed = true

        logger.info(
          message: "github_sync.needs_input_label_removed",
          project_id: project.id,
          issue_id: issue.id,
          issue_number: issue.github_number,
          enhance_issue_rounds: rounds_before_reset
        )
      end

      changed
    end

    # @spec GITHUB-SYNC-014
    def repair_questionless_needs_input(project, synced_issues, client:, ignored_issue_ids: [])
      return false if upstream_issue_write_skipped?(project, "remove_needs_input_label")

      repair_labels = project.needs_input_labels
      synced_issues = Array(synced_issues)
      return false if synced_issues.empty?

      ignored_issue_ids = ignored_issue_ids.to_set
      changed = false
      synced_issues.each_with_index do |issue_data, index|
        heartbeat("fetch_issues.questionless_needs_input", project_id: project.id, issue_id: issue_data[:id], index: index, total: synced_issues.size)
        next if ignored_issue_ids.include?(issue_data[:id])

        issue = project.issues.find(issue_data[:id])
        next if issue.github_state == "closed" || issue.paid_state != "needs_input"
        next if pending_clarifying_questions_for(project, issue).any?
        next unless issue.reload.paid_state == "needs_input"

        next unless remove_invalid_needs_input_labels(client, project, issue, repair_labels)

        issue.update!(
          paid_state: "failed",
          labels: Array(issue.labels) - repair_labels,
          needs_input_questions: nil
        )
        changed = true

        logger.info(
          message: "github_sync.questionless_needs_input_repaired",
          project_id: project.id,
          issue_id: issue.id,
          issue_number: issue.github_number
        )
      end

      changed
    end

    # @spec GITHUB-SYNC-012
    def detect_needs_input_label_additions(project, synced_issues, client:)
      return false if upstream_issue_write_skipped?(project, "remove_needs_input_label")

      cleanup_orphaned_needs_input_labels(project, synced_issues, client:) do |issue_data, labels|
        Array(issue_data[:added_labels]) & labels
      end
    end

    # A prior sync may already have persisted a manually added label before
    # this behavior shipped. Re-evaluate it so orphaned status markers receive
    # the same cleanup. Rows with persisted questions belong to state-drift
    # repair instead, which preserves a real clarification gate.
    # @spec GITHUB-SYNC-012
    def repair_orphaned_needs_input_labels(project, client:)
      return false if upstream_issue_write_skipped?(project, "remove_needs_input_label")

      cleanup_orphaned_needs_input_labels(project, orphaned_needs_input_label_candidates(project), client:) do |issue_data, labels|
        Array(issue_data[:labels]) & labels
      end
    end

    def orphaned_needs_input_label_candidates(project)
      return [] if project.needs_input_labels.empty?

      project.issues
        .where(github_state: "open", is_pull_request: false)
        .where.not(paid_state: "needs_input")
        .where(needs_input_questions: nil)
        .where(orphaned_needs_input_label_evaluated_at: nil)
        .where(or_label_conditions(project.needs_input_labels))
        .order(:id)
        .limit(ORPHANED_NEEDS_INPUT_LABEL_BATCH_SIZE)
        .pluck(:id, :labels)
        .map { |id, labels| { id:, labels: } }
    end

    def or_label_conditions(labels)
      conditions = labels.map { "labels @> ?::jsonb" }.join(" OR ")
      [ conditions, *labels.map { |label| [ label ].to_json } ]
    end

    def cleanup_orphaned_needs_input_labels(project, synced_issues, client:)
      labels = project.needs_input_labels
      changed = false

      Array(synced_issues).each_with_index do |issue_data, index|
        heartbeat("fetch_issues.orphaned_needs_input", project_id: project.id, issue_id: issue_data[:id], index: index, total: synced_issues.size)
        issue = project.issues.find(issue_data[:id])
        next if issue.paid_state == "needs_input" || issue.needs_input_questions.present?

        label_trust = yield(issue_data, labels).to_h do |label|
          [ label, Automation::LabelPolicy.label_addition_trust(project, issue, label) ]
        end
        next if label_trust.value?(:unknown)

        orphaned_labels = label_trust.select { |_label, trust| trust == :trusted }.keys
        unless orphaned_labels.empty?
          next unless remove_invalid_needs_input_labels(client, project, issue, orphaned_labels)

          issue.update!(labels: Array(issue.labels) - orphaned_labels)
          post_manually_added_needs_input_label_comment(client, project, issue, orphaned_labels)
          changed = true

          logger.info(
            message: "github_sync.needs_input_label_added_ignored",
            project_id: project.id,
            issue_id: issue.id,
            issue_number: issue.github_number,
            labels: orphaned_labels
          )
        end

        issue.update!(orphaned_needs_input_label_evaluated_at: Time.current)
      end

      changed
    end

    def post_manually_added_needs_input_label_comment(client, project, issue, labels)
      client.add_comment(project.full_name, issue.github_number, manually_added_needs_input_label_comment(labels))
    rescue GithubClient::Error => e
      logger.warn(
        message: "github_sync.needs_input_label_added_comment_failed",
        project_id: project.id,
        issue_id: issue.id,
        issue_number: issue.github_number,
        error: e.message
      )
    end

    def manually_added_needs_input_label_comment(labels)
      [
        "<!-- paid:manually-added-needs-input-label -->",
        "## Paid status label removed",
        "",
        "#{labels.to_sentence} is a Paid-managed status label. Adding it manually does not create Inbox clarifying questions or pause automation.",
        "",
        "Answer existing clarifying questions in the Inbox, or re-trigger the supported automation flow to request work. To pause automation, use `#{Issue::PAUSED_LABEL}`."
      ].join("\n")
    end

    # Restores the answer gate when another state writer leaves persisted
    # questions and their GitHub label behind. A parked create_feature run with
    # a clarification-round identity remains the owner of its own wait.
    # @spec GITHUB-SYNC-012 GITHUB-SYNC-014
    def repair_needs_input_state_drift(project, ignored_issue_ids: [])
      ignored_issue_ids = ignored_issue_ids.to_set
      changed = false

      needs_input_state_drift_candidates(project, ignored_issue_ids).find_each.with_index do |issue, index|
        heartbeat("fetch_issues.needs_input_state_drift", project_id: project.id, issue_id: issue.id, index: index)
        paid_state_before = nil
        repaired = issue.with_lock do
          issue.reload
          next false unless repairable_needs_input_state_drift?(project, issue)

          paid_state_before = issue.paid_state
          issue.update!(paid_state: "needs_input")
          true
        end
        next unless repaired

        changed = true
        logger.info(
          message: "github_sync.needs_input_state_repaired",
          project_id: project.id,
          issue_id: issue.id,
          issue_number: issue.github_number,
          paid_state_before: paid_state_before
        )
      end

      changed
    end

    def needs_input_state_drift_candidates(project, ignored_issue_ids)
      labels = project.needs_input_labels
      label_conditions = labels.map { "labels @> ?::jsonb" }.join(" OR ")

      project.issues
        .where(github_state: "open")
        .where.not(paid_state: "needs_input")
        .where.not(needs_input_questions: nil)
        .where(label_conditions, *labels.map { |label| [ label ].to_json })
        .where.not(id: ignored_issue_ids.to_a)
    end

    def repairable_needs_input_state_drift?(project, issue)
      return false if issue.github_state == "closed" || issue.paid_state == "needs_input"
      return false unless issue.needs_input_questions.present?
      return false unless project.needs_input_labels.any? { |label| issue.has_label?(label) }

      !AgentRun.awaiting_human_clarification.where(issue: issue).exists?
    end

    def pending_clarifying_questions_for(project, issue)
      ClarifyingQuestions::Load.call(project:, issue:)
    rescue GithubClient::Error => e
      logger.warn(
        message: "github_sync.questionless_needs_input_question_lookup_failed",
        project_id: project.id,
        issue_id: issue.id,
        issue_number: issue.github_number,
        error: e.message
      )
      [ :lookup_failed ]
    end

    def remove_invalid_needs_input_labels(client, project, issue, labels)
      present_labels = labels.select { |label| issue.has_label?(label) }
      return true if present_labels.empty?

      result = client&.remove_labels_from_issue(project.full_name, issue.github_number, present_labels)
      failures = Array(result&.fetch(:failed, []))
      failures.each do |failure|
        logger.warn(
          message: "github_sync.questionless_needs_input_label_remove_failed",
          project_id: project.id,
          issue_id: issue.id,
          issue_number: issue.github_number,
          label: failure[:label],
          error: failure[:error]
        )
      end
      failures.empty? && result.present?
    rescue GithubClient::Error => e
      logger.warn(
        message: "github_sync.questionless_needs_input_label_remove_failed",
        project_id: project.id,
        issue_id: issue.id,
        issue_number: issue.github_number,
        error: e.message
      )
      false
    end

    # GitHub -> App: mirrors the presence/absence of the `paid-paused` label
    # onto each issue's `paused` flag. Uses the resulting label state (not the
    # transition) so add and remove are both covered. Closed issues are skipped
    # so a paused flag survives a transient close/reopen.
    #
    # The `paused_at` epoch guards against clobbering a recent UI pause: if the
    # issue is paused locally but the label is absent on GitHub, and our local
    # transition (`paused_at`) is newer than what GitHub reflects
    # (`github_updated_at`), the divergence stems from our own (possibly failed)
    # label push rather than a GitHub-side removal — so re-push instead of
    # unpausing. Updates go through `update_columns` to avoid re-triggering the
    # Issue callback that would redundantly push a label that already matches.
    # NOTE: Coverage gap — incremental syncs only visit issues whose
    # `github_updated_at` advanced since `last_issue_sync_at`. A label-only
    # change that does not bump the issue's `updated_at` timestamp on GitHub
    # (e.g. due to clock skew) may be missed until the next full sync.
    def sync_paused_state(project, synced_issues)
      return false if project.label_integration_mode == "ignored"
      return false if upstream_issue_write_skipped?(project, "sync_paused_label")

      open_issues = synced_issues.reject { |data| data[:github_state] == "closed" }
      return false if open_issues.empty?

      # Fetch the already-paused set once so the common case (no `paid-paused`
      # label and not paused) needs no per-issue lookup at all.
      currently_paused_ids = project.issues
        .where(id: open_issues.map { |data| data[:id] }, paused: true)
        .pluck(:id).to_set

      changed = false

      open_issues.each_with_index do |issue_data, index|
        heartbeat("fetch_issues.sync_paused_state", project_id: project.id, issue_id: issue_data[:id], index: index, total: open_issues.size)
        desired_paused = Array(issue_data[:labels]).include?(Issue::PAUSED_LABEL)
        currently_paused = currently_paused_ids.include?(issue_data[:id])
        next if currently_paused == desired_paused

        issue = project.issues.find(issue_data[:id])

        if currently_paused && !desired_paused && recent_local_pause?(issue)
          re_push_paused_label(project, issue)
          next
        end

        if !currently_paused && desired_paused && recent_local_pause?(issue)
          re_remove_paused_label(project, issue)
          next
        end

        issue.update_columns(paused: desired_paused, paused_at: Time.current, updated_at: Time.current)
        changed = true

        logger.info(
          message: "github_sync.paused_state_synced",
          project_id: project.id,
          issue_id: issue.id,
          issue_number: issue.github_number,
          paused: desired_paused
        )
      end

      changed
    end

    def recent_local_pause?(issue)
      issue.paused_at.present? &&
        (issue.github_updated_at.nil? || issue.paused_at > issue.github_updated_at)
    end

    def re_push_paused_label(project, issue)
      project.client&.add_labels_to_issue(project.full_name, issue.github_number, [ Issue::PAUSED_LABEL ])

      logger.info(
        message: "github_sync.paused_label_repushed",
        project_id: project.id,
        issue_id: issue.id,
        issue_number: issue.github_number
      )
    rescue GithubClient::Error => e
      logger.warn(
        message: "github_sync.paused_label_repush_failed",
        project_id: project.id,
        issue_id: issue.id,
        issue_number: issue.github_number,
        error: e.message
      )
    end

    def re_remove_paused_label(project, issue)
      project.client&.remove_label_from_issue(project.full_name, issue.github_number, Issue::PAUSED_LABEL)

      logger.info(
        message: "github_sync.paused_label_reremoved",
        project_id: project.id,
        issue_id: issue.id,
        issue_number: issue.github_number
      )
    rescue GithubClient::NotFoundError
      # label was already absent — desired state achieved, no action needed
    rescue GithubClient::Error => e
      logger.warn(
        message: "github_sync.paused_label_reremove_failed",
        project_id: project.id,
        issue_id: issue.id,
        issue_number: issue.github_number,
        error: e.message
      )
    end

    # Parses dependency and parent/child relationships from issue comments.
    # Re-parses issues whose github_updated_at has advanced beyond their last
    # successful parse, as well as issues never parsed or whose previous parse
    # failed — relationships_parsed_at is only bumped on success, so transient
    # fetch errors naturally retry on the next sync. Trust-policy changes clear
    # relationships_parsed_at on the project's issues to force reparse (see
    # Project#invalidate_relationship_parsing_on_trust_change).
    def parse_issue_relationships(project, synced_issues)
      issues_relation = relationship_parse_candidates(project)

      candidate_count = issues_relation.count
      issue_limit = relationship_parse_issue_limit
      parse_budget_seconds = relationship_parse_budget_seconds
      issues = issues_relation.limit(issue_limit).to_a
      deferred_count = candidate_count - issues.size

      if candidate_count > 0
        logger.info(
          message: "github_sync.parse_issue_relationships",
          project_id: project.id,
          total_issues: project.issues.where(github_state: "open", is_pull_request: false).count,
          candidate_issues: candidate_count,
          selected_issues: issues.size,
          deferred_issues: deferred_count,
          issue_limit: issue_limit,
          budget_seconds: parse_budget_seconds
        )
      end

      client = project.client
      deadline = monotonic_now + parse_budget_seconds

      # Compute adjacency once before the loop for cycle detection. Within this
      # sync batch, deps created by earlier iterations won't be visible for cycle
      # detection until the next full sync — an acceptable trade-off vs N×DB reads.
      adjacency = IssueDependency.account_adjacency(project.account)
      parent_child_changed = false
      dependency_changed = false
      parsed_issue_numbers = []

      # Batch-fetch comments for all candidate issues in one GraphQL request
      # instead of N separate REST calls.
      comments_by_number = fetch_batch_comments(client, project, issues)

      issues.each_with_index do |issue, index|
        heartbeat("fetch_issues.parse_relationships", project_id: project.id, issue_id: issue.id, github_number: issue.github_number, index: index, total: issues.size)
        if index.positive? && monotonic_now >= deadline
          deferred_count += issues.size - index
          logger.warn(
            message: "github_sync.parse_issue_relationships_budget_exhausted",
            project_id: project.id,
            candidate_issues: candidate_count,
            processed_issues: index,
            deferred_issues: deferred_count,
            issue_limit: issue_limit,
            budget_seconds: parse_budget_seconds
          )
          break
        end

        parsed_before = issue.relationships_parsed_at
        check_rate_budget!(client)

        github_comments = comments_by_number[issue.github_number]
        # nil means the batch fetch failed entirely — skip ALL parsing for
        # this issue to avoid stale-removal of comment-derived deps.
        next if github_comments.nil?

        trusted_comments = github_comments
          .select { |c| project.trusted_github_user?(c.user&.login) }

        dependency_changed |= Issues::ParseDependencies.call(
          issue: issue, adjacency: adjacency, comments: trusted_comments, reconcile: false
        )
        parent_child_changed |= Issues::ParseParentChild.call(
          issue: issue, comments: trusted_comments.map { |comment| comment.body.to_s }
        )

        stamp_relationships_parsed(issue, parsed_before)
        parsed_issue_numbers << issue.github_number
      rescue GithubClient::RateLimitError
        # Always re-raise reactive rate-limit errors.
        raise
      rescue => e
        raise if e.is_a?(Temporalio::Error::ApplicationError) && e.type == "RateLimit"
        logger.warn(
          message: "github_sync.parse_issue_relationships_failed",
          project_id: project.id,
          issue_id: issue.id,
          github_number: issue.github_number,
          error_class: e.class.name,
          error: e.message
        )
      end

      # ParseParentChild returns true when either child-list reconciliation or
      # inline parent declarations changed visible issue relationships.
      synced_numbers = synced_issues.filter_map { |si| si[:github_number] }
      dependency_changed = resolve_external_dependencies(project, synced_numbers) || dependency_changed
      reconcile_dependency_cycles(project.account) if dependency_changed
      CycleAnalyses::ConfirmPendingSync.call(project:, issue_numbers: parsed_issue_numbers)
      parent_child_changed || dependency_changed
    end

    def reconcile_dependency_cycles(account)
      cycles = Issues::DependencyCycles.call(account:)
      CycleAnalyses::AutoStart.call(cycles:)
      Dashboard::CacheVersion.bump(account, scope: Dashboard::CacheVersion::LISTS_SCOPE)
    end

    def relationship_parse_candidates(project)
      project.issues
        .where(github_state: "open", is_pull_request: false)
        .where.not(github_updated_at: nil)
        .where("relationships_parsed_at IS NULL OR relationships_parsed_at < github_updated_at")
        .order(:relationships_parsed_at, :github_updated_at, :id)
    end

    # @spec GITHUB-SYNC-016 PARTIAL-CLOSEOUT-037 AUTO-PICK-QUEUE-008
    def repair_completed_open_issues(project, client)
      return false if upstream_issue_write_skipped?(project, "add_recommend_close_label")

      candidates = completed_open_issue_repair_candidates(project)
      return false if candidates.empty?

      source_runs = AgentRun.where(
        project: project, status: "completed", goal: "create_pr", issue_id: candidates.map(&:id)
      ).where.not(pull_request_number: nil)
        .select("DISTINCT ON (issue_id) agent_runs.id, agent_runs.issue_id, agent_runs.pull_request_number")
        .order(:issue_id, completed_at: :desc, id: :desc)
        .index_by(&:issue_id)
      return false if source_runs.empty?

      pr_numbers = source_runs.values.map(&:pull_request_number).uniq
      candidates.select! { |issue| source_runs.key?(issue.id) }
      return false if candidates.empty?

      source_pull_requests = project.issues
        .pull_requests_only
        .where(github_number: pr_numbers)
        .index_by(&:github_number)

      repaired = candidates.reject do |issue|
        pr_number = source_runs.fetch(issue.id).pull_request_number
        source_pull_requests[pr_number]&.closing_referenced_issue_numbers&.include?(issue.github_number)
      end
      return false if repaired.empty?

      # The reconciliation JSON can be large; only fetch it for issues whose
      # source PR actually lacks a closing reference.
      repair_runs = AgentRun.where(id: repaired.map { |issue| source_runs.fetch(issue.id).id })
        .select(:id, :issue_id, :pull_request_number, :pull_request_url, :reconciliation)
        .index_by(&:issue_id)
      repaired.map do |issue|
        source_run = repair_runs[issue.id]
        next false unless source_run

        repair_non_closing_source_issue(
          client,
          project,
          issue,
          source_pull_requests.values_at(source_run.pull_request_number).compact,
          source_run
        )
      end.any?
    end

    def completed_open_issue_repair_candidates(project)
      open_issues = project.issues.where(github_state: "open", is_pull_request: false)
      stale_states = open_issues.where(paid_state: %w[completed recommend_close analyzed])
      review_holds = open_issues.where(paid_state: "manual_review")
        .where("manual_review_reason LIKE ?", "#{non_closing_pr_review_reason_prefix}%")
      stale_states.or(review_holds).to_a
    end

    def repair_non_closing_source_issue(client, project, issue, source_pull_requests, source_run)
      return false unless remove_stale_recommend_close_label(client, project, issue)

      merged = source_pull_requests.any? { |pull_request| pull_request.pr_review_phase == "merged" }
      attributes = if merged
        { paid_state: "analyzed", manual_review_reason: nil }
      elsif source_pull_requests.any? { |pull_request| pull_request.github_state == "open" &&
          pull_request.github_url == source_run.pull_request_url } &&
          awaiting_source_pr_audit?(issue, source_run)
        { paid_state: "analyzed", manual_review_reason: nil }
      else
        reason = non_closing_pr_review_reason(source_pull_requests, [ source_run.pull_request_number ])
        reason += " The source issue changed since Paid assessed this PR; review the current requirements before merge." if source_intent_changed?(issue, source_run)
        { paid_state: "manual_review", manual_review_reason: reason }
      end
      return false if issue.paid_state == attributes[:paid_state] && issue.manual_review_reason == attributes[:manual_review_reason]

      issue.update!(attributes)
      next_action = if merged
        "acceptance_audit"
      elsif attributes[:paid_state] == "analyzed"
        "await_source_pr"
      else
        "review_or_merge"
      end

      logger.info(
        message: "github_sync.non_closing_source_pr_repaired",
        project_id: project.id,
        issue_number: issue.github_number,
        pull_request_numbers: source_pull_requests.map(&:github_number),
        next_action:
      )
      true
    end

    def awaiting_source_pr_audit?(issue, source_run)
      reconciliation = source_run.reconciliation
      assessment = reconciliation["assessment"]
      return false unless assessment.is_a?(Hash)

      criteria = assessment["criteria"]
      source_closure = reconciliation["source_closure"]
      source_closure.is_a?(Hash) && source_closure["disposition"] == "track" &&
        assessment["classification"] == "awaiting_final_audit" && assessment["gaps"] == [] &&
        criteria.is_a?(Array) && criteria.any? { |criterion| criterion.is_a?(Hash) && criterion["state"] == "unknown" } &&
        criteria.all? { |criterion| criterion.is_a?(Hash) && criterion["state"].in?(%w[satisfied unknown]) } &&
        assessment["next_action"].is_a?(Hash) && assessment["next_action"]["kind"] == "audit_shipped_change" &&
        assessment["intent_revision"] == PartialCloseouts::Assessment.intent_revision_for(issue)
    end

    def source_intent_changed?(issue, source_run)
      assessment = source_run.reconciliation["assessment"]
      return false unless assessment.is_a?(Hash)

      revision = assessment["intent_revision"]
      revision.present? && revision != PartialCloseouts::Assessment.intent_revision_for(issue)
    end

    def non_closing_pr_review_reason_prefix = "Paid closeout is waiting on its source pull request:"

    def non_closing_pr_review_reason(source_pull_requests, source_pr_numbers)
      pull_requests = source_pull_requests.map do |pull_request|
        "##{pull_request.github_number} is #{pull_request.pr_review_phase || pull_request.github_state}"
      end
      if pull_requests.empty?
        pull_requests = source_pr_numbers.map { |number| "##{number} has not synchronized yet" }
      end

      "#{non_closing_pr_review_reason_prefix} #{pull_requests.join(', ')}. Review and merge the PR before final acceptance can be audited."
    end

    def remove_stale_recommend_close_label(client, project, issue)
      label = project.label_for_stage("recommend_close") ||
        Activities::HandleNoOutputIssueRunActivity::PAID_RECOMMEND_CLOSE_LABEL
      return true unless issue.has_label?(label)

      client.remove_label_from_issue(project.full_name, issue.github_number, label)
      true
    rescue GithubClient::Error => e
      logger.warn(
        message: "github_sync.completed_open_issue_stale_label_remove_failed",
        project_id: project.id,
        issue_id: issue.id,
        issue_number: issue.github_number,
        error: e.message
      )
      false
    end

    def resolve_external_dependencies(project, synced_numbers)
      scope = IssueDependency
        .joins(issue: :project)
        .where(depends_on_issue_id: nil)
        .where(depends_on_owner: project.owner.downcase, depends_on_repo: project.repo.downcase)
        .where(projects: { account_id: project.account_id })

      # Only check external deps whose depends_on_number was synced in this run
      scope = scope.where(depends_on_number: synced_numbers) if synced_numbers.any?

      # Include pull requests so stale external deps that point at a PR in
      # this project (e.g. "Depends on owner/repo#<PR number>") get promoted
      # to local deps on sync instead of staying blocked. ready_for_work
      # then evaluates the PR's github_state correctly.
      issues_by_number = project.issues
        .where(github_number: scope.select(:depends_on_number))
        .index_by(&:github_number)

      changed = false

      scope.find_each.with_index do |dep, index|
        heartbeat("fetch_issues.resolve_external_dependency", project_id: project.id, issue_id: dep.issue_id, depends_on_number: dep.depends_on_number, index: index)
        resolved_issue = issues_by_number[dep.depends_on_number]
        next unless resolved_issue

        if IssueDependency.exists?(issue_id: dep.issue_id, depends_on_issue_id: resolved_issue.id)
          dep.destroy!
          changed = true
          next
        end

        begin
          dep.update!(
            depends_on_issue: resolved_issue,
            depends_on_owner: nil,
            depends_on_repo: nil,
            depends_on_number: nil
          )
          changed = true
        rescue ActiveRecord::RecordNotUnique => e
          logger.warn(
            message: "github_sync.resolve_external_dependency_duplicate",
            project_id: project.id,
            dependency_id: dep.id,
            issue_id: dep.issue_id,
            depends_on_issue_id: resolved_issue.id,
            error_class: e.class.name,
            error: e.message
          )
          dep.destroy!
          changed = true
        end
      end

      changed
    rescue => e
      logger.warn(
        message: "github_sync.resolve_external_dependencies_failed",
        project_id: project.id,
        error_class: e.class.name,
        error: e.message
      )
      false
    end

    # Batch-fetches comments for all candidate issues in a single GraphQL request.
    # Returns a Hash mapping issue number to an array of comment objects, or nil
    # for issues whose comments could not be fetched. Returning nil (vs empty
    # array) lets callers distinguish "no comments" from "fetch failed", avoiding
    # accidental deletion of comment-derived dependencies.
    def fetch_batch_comments(client, project, issues)
      issue_numbers = issues.map(&:github_number)
      return {} if issue_numbers.empty?

      result = client.issue_comments_batch(project.issue_target_repository, issue_numbers)
      issue_numbers.to_h { |n| [ n, result.fetch(n, []) ] }
    rescue GithubClient::RateLimitError
      raise
    rescue => e
      logger.warn(
        message: "github_sync.fetch_batch_comments_failed",
        project_id: project.id,
        issue_count: issues.size,
        error_class: e.class.name,
        error: e.message
      )
      issues.map { |issue| [ issue.github_number, nil ] }.to_h
    end

    def relationship_parse_issue_limit
      Integer(ENV.fetch("FETCH_ISSUES_RELATIONSHIP_PARSE_ISSUE_LIMIT", DEFAULT_RELATIONSHIP_PARSE_ISSUE_LIMIT))
    end

    def relationship_parse_budget_seconds
      Integer(ENV.fetch("FETCH_ISSUES_RELATIONSHIP_PARSE_BUDGET_SECONDS", DEFAULT_RELATIONSHIP_PARSE_BUDGET_SECONDS))
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def close_stale_issues(project, github_issues, truncated: false, incremental: false)
      # When the fetch was truncated by the DEFAULT_MAX_PAGES cap, the fetched list
      # is not an authoritative snapshot. Closing issues not in this list
      # would incorrectly close still-open GitHub issues that were beyond
      # the page limit. Skip stale-closure entirely in this case.
      #
      # Incremental fetches (with `since`) only return recently-updated issues,
      # not all open issues, so the result set is not exhaustive. However, any
      # issue whose state changed to closed on GitHub will appear in the
      # incremental results (because closing updates `updated_at`), so
      # sync_issue will set its github_state to "closed" via the normal path.
      # Skip the bulk stale-closure pass to avoid false positives.
      if truncated || incremental
        reason = truncated ? "fetch_truncated" : "incremental_fetch"
        level = truncated ? :warn : :info
        logger.public_send(level,
          message: "github_sync.stale_closure_skipped",
          project_id: project.id,
          reason: reason
        )
        return 0
      end

      fetched_github_ids = github_issues.map(&:id).to_set
      # Only close stale issues that were directly fetched from the GitHub
      # issues API. Synthetic issues (e.g. from code scanning alerts)
      # are intentionally excluded from this stale-closure pass and are
      # reconciled by ScanSecurityAlertsActivity instead.
      github_sourced = project.issues.where(github_state: "open", source: Issue::GITHUB_SOURCE)
      stale_issues = if fetched_github_ids.empty?
        github_sourced
      else
        github_sourced.where.not(github_issue_id: fetched_github_ids)
      end
      count = stale_issues.count

      if count > 0
        stale_issues.update_all(github_state: "closed", updated_at: Time.current)

        logger.info(
          message: "github_sync.closed_stale_issues",
          project_id: project.id,
          count: count
        )
      end

      count
    end

    def reconcile_open_pull_requests(project, client)
      open_pr_numbers, truncated = fetch_open_pull_request_numbers(client, project.full_name)
      return { changed: false, closed_count: 0, open_pull_request_numbers: [] } if truncated

      backfilled_count = backfill_open_pull_requests(project, client, open_pr_numbers)
      dependency_changed = open_pr_numbers.any? && resolve_external_dependencies(project, open_pr_numbers)
      closed_count = close_stale_pull_requests(project, open_pr_numbers, client: client)
      upstream_result = reconcile_open_upstream_pull_requests(project, client)

      {
        changed: backfilled_count.positive? || dependency_changed || closed_count.positive? || upstream_result[:changed],
        closed_count: closed_count + upstream_result[:closed_count],
        open_pull_request_numbers: open_pr_numbers
      }
    end

    # Upstream PRs are not covered by the fork webhook or scanner paths. Poll
    # their configured repository so a remotely merged or closed PR no longer
    # blocks its source issue from another run.
    # @spec UPSTREAM-PR-005
    def reconcile_open_upstream_pull_requests(project, client)
      return { changed: false, closed_count: 0 } unless project.upstream_pr_target?

      upstream_client = project.git_push_fallback_client || client
      open_numbers, truncated = fetch_open_pull_request_numbers(upstream_client, project.upstream_full_name)
      return { changed: false, closed_count: 0 } if truncated

      closed_count = close_stale_pull_requests(
        project,
        open_numbers,
        client: upstream_client,
        repo_full_name: project.upstream_full_name,
        source: Issue::UPSTREAM_PULL_REQUEST_SOURCE
      )
      { changed: closed_count.positive?, closed_count: closed_count }
    rescue GithubClient::AuthenticationError, GithubClient::NotFoundError, GithubClient::ApiError => e
      logger.warn(
        message: "github_sync.upstream_pull_request_reconciliation_failed",
        project_id: project.id,
        upstream_full_name: project.upstream_full_name,
        error: e.message
      )
      { changed: false, closed_count: 0 }
    end

    def fetch_open_pull_request_numbers(client, repo_full_name)
      prs = []
      page = 1
      truncated = false

      loop do
        heartbeat("fetch_issues.pull_request_page", repo: repo_full_name, page: page)
        page_prs = client.pull_requests(repo_full_name, state: "open", per_page: DEFAULT_PER_PAGE, page: page)
        break if page_prs.empty?

        prs.concat(page_prs)
        break if page_prs.size < DEFAULT_PER_PAGE

        page += 1
        next unless page > DEFAULT_MAX_PAGES

        truncated = client.pull_requests(repo_full_name, state: "open", per_page: DEFAULT_PER_PAGE, page: page).any?
        logger.warn(
          message: "github_sync.fetch_pull_requests_page_limit",
          repo: repo_full_name,
          fetched_count: prs.size,
          max_pages: DEFAULT_MAX_PAGES
        ) if truncated
        break
      end

      [ prs.map(&:number).uniq, truncated ]
    end

    def backfill_open_pull_requests(project, client, open_pr_numbers)
      return 0 if open_pr_numbers.empty?

      # The fork of an upstream-targeted project is not a work-item source:
      # its pull requests are never persisted locally. Upstream PRs are
      # recorded with source: upstream_pull_request when Paid creates them
      # and reconciled by reconcile_open_upstream_pull_requests.
      # @spec UPSTREAM-ISSUE-001 UPSTREAM-ISSUE-002
      return 0 if project.upstream_pr_target?

      existing_open_numbers = project.issues
        .pull_requests_only
        .where(github_state: "open", github_number: open_pr_numbers)
        .pluck(:github_number)
        .to_set

      missing_numbers = open_pr_numbers - existing_open_numbers.to_a

      missing_numbers.each_with_index do |number, index|
        heartbeat("fetch_issues.backfill_pull_request", project_id: project.id, pr_number: number, index: index, total: missing_numbers.size)
        github_issue = client.issue(project.full_name, number)
        sync_issue(project, github_issue, client: client)
      end

      missing_numbers.size
    end

    def close_stale_pull_requests(project, open_pr_numbers, client:, repo_full_name: project.full_name, source: Issue::GITHUB_SOURCE)
      stale_prs = project.issues
        .pull_requests_only
        .where(github_state: "open", source: source)
      stale_prs = stale_prs.where.not(github_number: open_pr_numbers) if open_pr_numbers.any?

      count = stale_prs.count
      return 0 if count.zero?

      # Snapshot escalated PRs before the bulk state change. A human resolving
      # an escalation usually merges or closes the PR directly on GitHub, which
      # lands here rather than in MergePullRequestActivity, so this is the main
      # path that must clear the now-stale paid-escalated label.
      escalated_stale = stale_prs.where(pr_review_phase: "escalated").to_a

      merged_observations, unmerged_numbers, unknown_numbers = partition_by_merge_status(
        client, repo_full_name, stale_prs.pluck(:github_number)
      )
      merged_numbers = merged_observations.keys

      if merged_numbers.any?
        merged_pull_requests = project.issues
          .pull_requests_only
          .where(project_id: project.id, source: source, github_number: merged_numbers)
        merged_work_items = merged_pull_requests.to_a
        persist_merged_pull_requests(merged_work_items, merged_observations)
        Automation::CompleteContinuationGrants.call(work_items: merged_work_items, endpoint: "merge")
      end

      if unmerged_numbers.any?
        project.issues
          .pull_requests_only
          .where(project_id: project.id, source: source, github_number: unmerged_numbers)
          .update_all(github_state: "closed", updated_at: Time.current)
      end

      closed_numbers = merged_numbers.size + unmerged_numbers.size

      closed_set = (merged_numbers + unmerged_numbers).to_set
      clear_stale_escalation_labels(
        project,
        client,
        escalated_stale.select { |pr| closed_set.include?(pr.github_number) },
        repo_full_name: repo_full_name
      )

      logger.info(
        message: "github_sync.closed_stale_pull_requests",
        project_id: project.id,
        count: closed_numbers,
        merged_count: merged_numbers.size,
        unknown_count: unknown_numbers.size
      )

      closed_numbers
    end

    def partition_by_merge_status(client, repo_full_name, pr_numbers)
      merged_observations = {}
      unmerged_numbers = []
      unknown_numbers = []

      pr_numbers.each_with_index do |number, index|
        heartbeat("fetch_issues.partition_pr_merge_status", repo: repo_full_name, pr_number: number, index: index, total: pr_numbers.size)
        github_pr = client.pull_request(repo_full_name, number)
        if github_pr.merged_at.present? || github_pr.merged == true
          merged_observations[number] = github_pr.respond_to?(:merge_commit_sha) ? github_pr.merge_commit_sha : nil
        else
          unmerged_numbers << number
        end
      rescue GithubClient::RateLimitError
        raise
      rescue => e
        logger.warn(
          message: "github_sync.stale_pr_merge_check_failed",
          repo: repo_full_name,
          pr_number: number,
          error_class: e.class.name,
          error: e.message
        )
        unknown_numbers << number
      end

      [ merged_observations, unmerged_numbers, unknown_numbers ]
    end

    def persist_merged_pull_requests(pull_requests, observations)
      now = Time.current
      rows = pull_requests.map do |pull_request|
        pull_request.attributes.merge(
          "github_state" => "closed",
          "pr_review_phase" => "merged",
          "merged_commit_sha" => observations.fetch(pull_request.github_number) || pull_request.merged_commit_sha,
          "updated_at" => now
        )
      end
      Issue.upsert_all(
        rows,
        unique_by: :id,
        update_only: %i[github_state pr_review_phase merged_commit_sha updated_at],
        record_timestamps: false
      )
    end

    # Clears the paid-escalated label from PRs that left the open set while
    # still escalated. Bounded to the escalated subset so it adds at most a
    # handful of API calls per sweep. Best-effort per PR: a failure on one PR
    # must not abort syncing the rest.
    def clear_stale_escalation_labels(project, client, escalated_prs, repo_full_name: project.full_name)
      return if escalated_prs.empty?

      escalated_prs.each_with_index do |issue, index|
        heartbeat("fetch_issues.clear_stale_escalation", project_id: project.id, issue_id: issue.id, pr_number: issue.github_number, index: index, total: escalated_prs.size)
        next unless issue.has_label?(PAID_ESCALATED_LABEL)

        begin
          unless upstream_issue_write_skipped?(project, "remove_escalated_label", issue: issue)
            client.remove_label_from_issue(repo_full_name, issue.github_number, PAID_ESCALATED_LABEL)
          end
        rescue GithubClient::Error => e
          logger.warn(
            message: "github_sync.remove_stale_escalation_label_failed",
            project_id: project.id,
            pr_number: issue.github_number,
            error: e.message
          )
        end

        issue.update_columns(labels: issue.labels - [ PAID_ESCALATED_LABEL ], updated_at: Time.current)
      end
    end

    # Mirrors reconcile_open_pull_requests for issues. Fetches all open issue
    # numbers from GitHub and closes locally-open issues not in that set.
    # Gated by ISSUE_RECONCILIATION_INTERVAL (default 1 hour) to limit API cost.
    def reconcile_open_issues(project, client, eager_queue_enabled: false, eligible_issues: nil, open_pull_request_numbers: [])
      return { changed: false, closed_count: 0 } unless issue_reconciliation_due?(project)

      open_numbers, truncated = fetch_open_issue_numbers(client, project)
      synced_issues = []

      project.update_columns(last_issue_reconciliation_at: Time.current)

      if truncated
        logger.warn(
          message: "github_sync.issue_reconciliation_skipped_truncated",
          project_id: project.id
        )
        return { changed: false, closed_count: 0 }
      end

      backfilled_count = backfill_open_issues(
        project,
        client,
        open_numbers,
        synced_issues: synced_issues,
        eager_queue_enabled: eager_queue_enabled,
        eligible_issues: eligible_issues
      )
      reconciled_count = reconcile_open_issue_state(
        project,
        client,
        open_numbers,
        synced_issues: synced_issues,
        eager_queue_enabled: eager_queue_enabled,
        eligible_issues: eligible_issues
      )

      stale = project.issues
        .where(github_state: "open", is_pull_request: false, source: Issue::GITHUB_SOURCE)
      stale = stale.where.not(github_number: open_numbers) if open_numbers.any?

      count = stale.count
      if count > 0
        stale.update_all(github_state: "closed", updated_at: Time.current)

        logger.info(
          message: "github_sync.reconciled_stale_issues",
          project_id: project.id,
          count: count
        )
      end

      {
        changed: backfilled_count.positive? || reconciled_count.positive? || count.positive?,
        closed_count: count,
        authoritatively_synced_issue_ids: synced_issues.filter_map { |issue_data| issue_data[:id] if issue_data[:trusted] },
        synced_issues: questionless_needs_input_candidates(
          project,
          synced_issues,
          open_numbers,
          open_pull_request_numbers
        )
      }
    end

    def backfill_open_issues(project, client, open_issue_numbers, synced_issues:, eager_queue_enabled: false, eligible_issues: nil)
      return 0 if open_issue_numbers.empty?

      existing_open_numbers = project.issues
        .where(github_state: "open", is_pull_request: false, github_number: open_issue_numbers)
        .pluck(:github_number)
        .to_set

      missing_numbers = open_issue_numbers - existing_open_numbers.to_a

      missing_numbers.each_with_index do |number, index|
        heartbeat("fetch_issues.backfill_issue", project_id: project.id, issue_number: number, index: index, total: missing_numbers.size)
        github_issue = client.issue(project.issue_target_repository, number)
        synced_issues << sync_issue(
          project,
          github_issue,
          client: client,
          eager_queue_enabled: eager_queue_enabled,
          eligible_issues: eligible_issues
        )
      end

      missing_numbers.size
    end

    def reconcile_open_issue_state(project, client, open_issue_numbers, synced_issues:, eager_queue_enabled: false, eligible_issues: nil)
      reconciliation_cutoff = Time.current - ISSUE_RECONCILIATION_INTERVAL
      existing_open_numbers = project.issues
        .where(github_state: "open", is_pull_request: false, github_number: open_issue_numbers)
        .where("github_updated_at < ?", project.last_issue_sync_at)
        .where("reconciled_at IS NULL OR reconciled_at < github_updated_at OR reconciled_at < ?", reconciliation_cutoff)
        .pluck(:github_number)

      changed_count = 0
      existing_open_numbers.each_with_index do |number, index|
        heartbeat("fetch_issues.reconcile_issue", project_id: project.id, issue_number: number, index: index, total: existing_open_numbers.size)
        changed_count += 1 if reconcile_one_open_issue(
          project, client, number,
          synced_issues: synced_issues,
          eager_queue_enabled: eager_queue_enabled,
          eligible_issues: eligible_issues
        )
      end
      changed_count
    end

    def reconcile_one_open_issue(project, client, number, synced_issues:, eager_queue_enabled: false, eligible_issues: nil)
      github_issue = client.issue(project.issue_target_repository, number)
      result = sync_issue(
        project, github_issue,
        client: client,
        eager_queue_enabled: eager_queue_enabled,
        eligible_issues: eligible_issues
      )
      synced_issues << result
      project.issues.where(id: result[:id]).update_all(reconciled_at: Time.current)
      result[:changed]
    rescue GithubClient::RateLimitError
      raise
    rescue GithubClient::Error => e
      logger.warn(
        message: "github_sync.reconcile_open_issue_failed",
        project_id: project.id,
        issue_number: number,
        error_class: e.class.name,
        error: e.message
      )
      false
    end

    def issue_reconciliation_due?(project)
      last = project.last_issue_reconciliation_at
      last.nil? || last < ISSUE_RECONCILIATION_INTERVAL.ago
    end

    def questionless_needs_input_candidates(project, synced_issues, open_numbers, open_pull_request_numbers)
      candidate_ids = synced_issues.filter_map { |issue_data| issue_data[:id] }
      candidate_ids.concat(
        project.issues
          .where(github_state: "open", is_pull_request: false, paid_state: "needs_input", github_number: open_numbers)
          .pluck(:id)
      )
      candidate_ids.concat(
        project.issues
          .where(github_state: "open", is_pull_request: true, paid_state: "needs_input", github_number: open_pull_request_numbers)
          .pluck(:id)
      )
      candidate_ids.uniq.map { |id| { id: id } }
    end

    def fetch_open_issue_numbers(client, project)
      numbers = []
      page = 1
      truncated = false
      repo_full_name = project.issue_target_repository

      loop do
        heartbeat("fetch_issues.issue_page", repo: repo_full_name, page: page)
        page_issues = client.issues(repo_full_name, state: "open", per_page: DEFAULT_PER_PAGE, page: page)
        break if page_issues.empty?

        numbers.concat(
          page_issues
            .reject { |issue| issue.respond_to?(:pull_request) && issue.pull_request }
            .select { |issue| trusted_github_issue?(project, issue) }
            .filter_map(&:number)
        )
        break if page_issues.size < DEFAULT_PER_PAGE

        page += 1
        next unless page > DEFAULT_MAX_PAGES

        truncated = client.issues(repo_full_name, state: "open", per_page: DEFAULT_PER_PAGE, page: page).any?
        logger.warn(
          message: "github_sync.fetch_issue_numbers_page_limit",
          repo: repo_full_name,
          fetched_count: numbers.size,
          max_pages: DEFAULT_MAX_PAGES
        ) if truncated
        break
      end

      [ numbers.uniq, truncated ]
    end

    # Stamp relationships_parsed_at only if a concurrent trust-policy change
    # has not cleared it (see Project#invalidate_relationship_parsing_on_trust_change).
    # Uses a conditional UPDATE keyed on the value we observed when entering
    # the loop: if the column was NULLed by a concurrent invalidation, the
    # WHERE won't match and the next sync will re-parse under the new trust list.
    def stamp_relationships_parsed(issue, parsed_before)
      scope = Issue.where(id: issue.id)
      scope = if parsed_before.nil?
        scope.where(relationships_parsed_at: nil)
      else
        scope.where(relationships_parsed_at: parsed_before)
      end
      scope.update_all(relationships_parsed_at: issue.github_updated_at)
    end
  end
end
