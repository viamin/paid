# frozen_string_literal: true

module Activities
  class CreatePullRequestActivity < BaseActivity
    activity_name "CreatePullRequest"

    def execute(input)
      agent_run_id = input[:agent_run_id]
      agent_run = AgentRun.find(agent_run_id)
      return completion_result(agent_run) if agent_run.finished?

      track_phase(agent_run_id: agent_run_id, phase_key: "create_pull_request", phase_group: "post", agent_run: agent_run) do
        project = agent_run.project
        issue = agent_run.issue

        client = pull_request_client(project)
        expected_head_sha = input[:expected_head_sha]
        revision = nil
        if input.key?(:expected_head_sha)
          revision = branch_revision(client, project, agent_run, expected_head_sha)
          return revision if revision[:revision_mismatch]
        end

        # Pre-run guard: verify the branch exists on GitHub and check for
        # an existing open PR. This eliminates orphan branches (#1125) by
        # ensuring a PR is always created when the branch is present.
        branch_exists = branch_exists?(client, project, agent_run.branch_name, agent_run_id: agent_run_id)
        existing_pr = find_existing_pr(client, project, agent_run.branch_name, agent_run_id: agent_run_id)

        # LID planning runs are docs-only: verify the changed files
        # before creating or reusing the PR. If the agent edited code
        # outside of docs/ or the instruction file, fail the run instead
        # of publishing a misleading "Planning PR". This check runs
        # regardless of whether the PR is new or already exists, so a
        # retry that finds an open PR cannot bypass it.
        if agent_run.lid_planning_goal?
          # Fetch changed files once and thread the result into both checks
          # (allowlist then output contract) to avoid a redundant GitHub
          # compare request on every lid_planning PR creation.
          changed_files = validate_lid_planning_changed_files!(agent_run, client)
          enforce_lid_planning_contract!(agent_run, changed_files: changed_files)
        end

        # create_feature runs are docs-only (RDR markdown under docs/rdrs/):
        # verify the changed files and enforce the RDR output contract
        # before opening the PR. Mirrors the lid_planning guard.
        # @spec CREATE-FEATURE-003
        if agent_run.create_feature_goal?
          changed_files = validate_create_feature_changed_files!(agent_run, client)
          enforce_create_feature_contract!(agent_run, changed_files: changed_files, client: client)
        end

        # RDR-056 (Strict TDD): reject test_writing/test_fixing/refactor runs
        # that alter files outside their allowed write boundary before the PR
        # is created or updated. Runs regardless of goal, so mutation-driven
        # fixes are held to the same boundary as manual edits.
        # @spec TDD-GUARD-004
        if agent_run.tdd_governed?
          validate_tdd_write_guard!(agent_run, client)
        end

        # Bootstrap has its own narrow harness boundary. It does not alter the
        # TDD phase guard because later red/green runs must retain their exact
        # test_writing/test_fixing/refactor semantics.
        # @spec PROJECT-READINESS-008
        if agent_run.bootstrap_readiness_goal?
          validate_bootstrap_write_guard!(agent_run, client)
        end

        pr_body = nil

        if existing_pr
          pr = existing_pr
          pr_action = "reused"
        elsif branch_exists
          pr_body = build_pr_body(issue, agent_run, client: client)
          pr, pr_action = create_pull_request_or_reuse(
            client, project, agent_run, issue, pr_body, agent_run_id: agent_run_id
          )
          return pr if pr.is_a?(Hash)
        else
          # Branch confirmed missing (404). Raise so Temporal retries —
          # the branch may appear after a push that is still in flight.
          raise "Branch #{agent_run.branch_name} does not exist on GitHub"
        end

        record_shipped_verification_result(agent_run)

        # Persist completion as the very first step after obtaining the PR,
        # before any best-effort post-processing. This ensures a retry
        # cannot overwrite status via MarkAgentRunFailedActivity.
        # A blocked completion-verification gate is a deterministic project
        # failure (the gate's decision cannot change without operator action),
        # so the raise is rescued here to run the same reconcile work that
        # would have run on success — labels, body refresh, sync — before
        # re-raising. Without this rescue the workflow rescue marks the run
        # failed but the PR lives on GitHub without Paid-managed labels or
        # the body refresh, and a retry under DEFAULT_RETRY_POLICY's 3
        # attempts would still skip the work because the raise propagates
        # before reconcile_pull_request runs.
        completed = begin
          agent_run.complete!(
            result_commit: agent_run.result_commit_sha,
            pr_url: pr.html_url,
            pr_number: pr.number
          )
        rescue AppleVerificationAttempts::GateEnforcement::RequiredVerificationFailed
          reconcile_pull_request(
            agent_run,
            client,
            project,
            pr,
            pr_action,
            pr_body: pr_body,
            issue: issue,
            llm_generated_description: pr_body&.fetch(:llm_generated_description, false)
          )
          raise
        end
        reconcile_pull_request(
          agent_run,
          client,
          project,
          pr,
          pr_action,
          pr_body: pr_body,
          issue: issue,
          llm_generated_description: pr_body&.fetch(:llm_generated_description, false)
        )

        if completed
          capture_session_summary_if_needed(agent_run)
          # @spec FEATURE-APPROVAL-015 — record the design PR on the
          # FeatureIntent the agent run is attached to (create_feature
          # produces an RDR PR, lid_planning produces a LID Planning PR;
          # head SHA comes from the GitHub API response, never from the
          # agent's output).
          attach_to_feature_intent!(agent_run, pr)
        else
          logger.info(
            message: "agent_execution.pull_request_completion_skipped",
            agent_run_id: agent_run_id,
            status: agent_run.reload.status,
            pull_request_url: pr.html_url
          )
        end

        { agent_run_id: agent_run_id, pull_request_url: pr.html_url, pull_request_number: pr.number }.merge(revision || {})
      end
    end

    private

    # @spec PARTIAL-CLOSEOUT-073
    def branch_revision(client, project, agent_run, expected_head_sha)
      remote_head_sha = client.ref(project.full_name, "heads/#{agent_run.branch_name}").object.sha.to_s
      if ActiveSupport::SecurityUtils.secure_compare(remote_head_sha, expected_head_sha.to_s)
        return record_verified_revision(agent_run, expected_head_sha, remote_head_sha)
      end

      logger.warn(
        message: "agent_execution.source_closure_revision_mismatch",
        agent_run_id: agent_run.id,
        branch: agent_run.branch_name
      )
      revision_result(agent_run.id, expected_head_sha, remote_head_sha, "moved")
    rescue GithubClient::NotFoundError
      revision_result(agent_run.id, expected_head_sha, nil, "missing")
    rescue GithubClient::Error, Faraday::Error => e
      # A provider or transport failure is neither drift nor success: it is
      # retained as an unavailable comparison and raised for the normal retry.
      logger.warn(
        message: "agent_execution.source_closure_revision_unavailable",
        agent_run_id: agent_run.id,
        branch: agent_run.branch_name,
        error_class: e.class.name
      )
      record_revision_observation(agent_run, expected_head_sha:, observed_head_sha: nil, comparison: "unavailable")
      raise
    end

    def record_verified_revision(agent_run, expected_head_sha, remote_head_sha)
      record_revision_observation(agent_run, expected_head_sha:, observed_head_sha: remote_head_sha,
        comparison: "verified")
      revision_result(agent_run.id, expected_head_sha, remote_head_sha, "verified")
    end

    def record_revision_observation(agent_run, expected_head_sha:, observed_head_sha:, comparison:)
      PartialCloseouts::SourceClosureRecovery.record_revision_observation!(
        agent_run:,
        revision_observation: { expected_head_sha:, observed_head_sha:, comparison: }
      )
    end

    def revision_result(agent_run_id, expected_head_sha, observed_head_sha, comparison)
      { agent_run_id:, revision_mismatch: comparison != "verified", expected_head_sha:, observed_head_sha:,
        revision_comparison: comparison }
    end

    # @spec FEATURE-APPROVAL-015 — wire the PR opened by this run to the
    # FeatureIntent the agent run is attached to. The kind is `rdr` for
    # create_feature runs and `lid_planning` for chained lid_planning
    # runs; everything else is a no-op so the same activity code can run
    # without goal-specific gates.
    #
    # @spec FEATURE-APPROVAL-019 — the same choke point materializes the
    # run's explicitly emitted questions and [inferred] decisions into
    # FeatureIntentDecision rows, so the Inbox decision sections render
    # what the run actually raised (never a fabricated default).
    def attach_to_feature_intent!(agent_run, pr)
      design_pr_kind = design_pr_kind_for(agent_run)
      return unless design_pr_kind

      brief_issue = agent_run.issue
      feature_intent = feature_intent_for(agent_run.project, brief_issue)
      return unless feature_intent

      FeatureIntents::AttachFromAgentRun.attach_design_pr(
        feature_intent: feature_intent,
        pull_request_number: pr.number,
        head_sha: pr.head&.sha.to_s,
        design_pr_kind: design_pr_kind
      )
      FeatureIntents::RecordRunDecisions.call(feature_intent: feature_intent, agent_run: agent_run)
    rescue => e
      logger.warn(
        message: "agent_execution.feature_intent_attach_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message
      )
    end

    def design_pr_kind_for(agent_run)
      return "lid_planning" if agent_run.lid_planning_goal?
      return "rdr" if agent_run.create_feature_goal?

      nil
    end

    def feature_intent_for(project, brief_issue)
      return nil unless project && brief_issue

      FeatureIntent.linked_to_issue(brief_issue).first
    end

    # Re-evaluates the PR gate after PushBranchActivity has persisted the
    # shipped SHA. The earlier post-run recording precedes that push and can
    # only bind a bundle-based attempt.
    # @spec APPLE-ATTEMPT-011
    def record_shipped_verification_result(agent_run)
      return if agent_run.worktree_path.blank?

      AgentRuns::VerificationResultRecorder.call(
        agent_run: agent_run,
        repo_path: agent_run.worktree_path,
        fallback_result: agent_run.verification_result,
        record_missing: false,
        result_commit: agent_run.result_commit_sha
      )
    end

    def completion_result(agent_run)
      {
        agent_run_id: agent_run.id,
        pull_request_url: agent_run.pull_request_url,
        pull_request_number: agent_run.pull_request_number,
        skipped: agent_run.pull_request_url.blank?,
        cancelled: agent_run.status == "cancelled"
      }
    end

    # Checks whether the branch exists on GitHub via the refs API.
    # Returns true when confirmed or when the check fails transiently
    # (optimistic — lets the caller attempt PR creation so GitHub is
    # the source of truth). Returns false only on a confirmed 404.
    def branch_exists?(client, project, branch_name, agent_run_id:)
      client.ref(project.full_name, "heads/#{branch_name}")
      true
    rescue GithubClient::NotFoundError
      logger.info(
        message: "agent_execution.branch_not_found",
        agent_run_id: agent_run_id,
        branch: branch_name
      )
      false
    rescue StandardError => e
      logger.warn(
        message: "agent_execution.branch_check_failed",
        agent_run_id: agent_run_id,
        branch: branch_name,
        error: e.message
      )
      true
    end

    # @spec UPSTREAM-PR-002 UPSTREAM-PR-004
    def find_existing_pr(client, project, branch_name, agent_run_id:)
      existing = client.pull_requests(
        pull_request_repository(project),
        head: existing_pr_head(project, branch_name),
        state: "open"
      )
      existing.first
    rescue GithubClient::ApiError, GithubClient::AuthenticationError, GithubClient::NotFoundError => e
      raise_upstream_permission_error!(project, e) if project.upstream_pr_target?

      log_pull_request_lookup_failure(agent_run_id, branch_name, e)
      nil
    rescue StandardError => e
      # Lookup is best-effort: a transient failure (including network-level
      # errors like Faraday::TimeoutError) must not become a new failure
      # mode introduced by the idempotency fix. Fall through to
      # create_pull_request and let GitHub be the source of truth.
      log_pull_request_lookup_failure(agent_run_id, branch_name, e)
      nil
    end

    def log_pull_request_lookup_failure(agent_run_id, branch_name, error)
      logger.warn(
        message: "agent_execution.pull_request_lookup_failed",
        agent_run_id: agent_run_id,
        branch: branch_name,
        error: error.message
      )
    end

    # Creates the PR, but treats a GitHub 422 "pull request already exists"
    # response as a reuse signal: a prior attempt (or a transient lookup
    # failure that masked an existing PR) already created the PR, so we
    # re-query and reuse it instead of letting the 422 retry pointlessly.
    # Returns a [pr, action] tuple where action is "created" or "reused".
    def create_pull_request_or_reuse(client, project, agent_run, issue, pr_body, agent_run_id:)
      pr = create_pull_request_for_source_issue(client, project, agent_run, issue, pr_body)
      [ pr, "created" ]
    rescue GithubClient::ApiError => e
      raise_upstream_permission_error!(project, e) if upstream_permission_error?(e)
      raise e unless pr_already_exists_error?(e)

      logger.info(
        message: "agent_execution.pull_request_create_conflict_reuse",
        agent_run_id: agent_run_id,
        branch: agent_run.branch_name,
        error: e.message
      )
      reused = find_existing_pr(client, project, agent_run.branch_name, agent_run_id: agent_run_id)
      raise e if reused.nil?

      reserve_pull_request!(agent_run, reused)
      [ reused, "reused" ]
    rescue GithubClient::AuthenticationError, GithubClient::NotFoundError => e
      raise_upstream_permission_error!(project, e)
    end

    # Converts only permission-class failures (401/403/404) into the fatal,
    # non-retryable UpstreamPullRequestPermissionDenied error. A transient
    # failure (e.g. a 5xx ApiError) must not become fatal here — the local
    # project path deliberately treats these as retryable/best-effort, and
    # upstream runs must not be held to a stricter standard than that for
    # infrastructure hiccups (see the comment on #find_existing_pr).
    def raise_upstream_permission_error!(project, error)
      raise error unless project.upstream_pr_target?
      raise error unless permission_denied_error?(error)

      raise Temporalio::Error::ApplicationError.new(
        "Unable to create upstream pull request: configure an active PAT fallback with access to #{project.upstream_full_name}",
        type: "UpstreamPullRequestPermissionDenied",
        non_retryable: true
      )
    end

    def permission_denied_error?(error)
      error.is_a?(GithubClient::AuthenticationError) ||
        error.is_a?(GithubClient::NotFoundError) ||
        (error.is_a?(GithubClient::ApiError) && error.status == 403)
    end

    # @spec EAGER-QUEUE-010
    def create_pull_request_for_source_issue(client, project, agent_run, issue, pr_body)
      return create_pull_request(client, project, agent_run, issue, pr_body) unless issue

      source = source_issue(issue)
      source.with_lock do
        reconcile_missing_source_pull_requests!(client, project, source)
        existing = source.associated_paid_pull_request
        raise_existing_implementation_pr!(agent_run, existing) if existing

        pr = create_pull_request(client, project, agent_run, issue, pr_body)
        reserve_pull_request!(agent_run, pr)
        pr
      end
    end

    # A run reserves its PR number before releasing the source issue lock, but
    # GitHub sync may not yet have created its local Issue row. Reconcile that
    # authoritative remote record before allowing a second branch to publish;
    # a transient lookup failure raises and is retried rather than becoming
    # permission to duplicate work.
    def reconcile_missing_source_pull_requests!(client, project, source_issue)
      repo = pull_request_repository(project)
      missing_pull_request_numbers(project, source_issue).each do |number|
        client.pull_request(repo, number)
        github_issue = client.issue(repo, number)
        Issues::UpsertFromGithub.call(
          project: project,
          github_issue: github_issue,
          source: project.upstream_pr_target? ? Issue::UPSTREAM_PULL_REQUEST_SOURCE : Issue::GITHUB_SOURCE
        )
      rescue GithubClient::NotFoundError
        next
      end
    end

    # `agent_runs.pull_request_number` holds upstream PR numbers for upstream
    # projects, so the local rows that can satisfy them must be restricted to
    # rows synced from the upstream repo (source: upstream_pull_request).
    # Without this restriction, a fork-side Issue row with a colliding number
    # (issue/PR numbers are per-repo, so collisions are ordinary) would be
    # treated as already-synced and the real upstream PR would never be
    # reconciled.
    def missing_pull_request_numbers(project, source_issue)
      produced_numbers = produced_pull_request_numbers(project, source_issue)
      synced_pull_requests = project.issues.pull_requests_only.where(github_number: produced_numbers)
      return produced_numbers - synced_pull_requests.pluck(:github_number) unless project.upstream_pr_target?

      synced_upstream = synced_pull_requests.where(source: Issue::UPSTREAM_PULL_REQUEST_SOURCE)
      (produced_numbers - synced_upstream.pluck(:github_number)) |
        synced_upstream.where(github_state: "open").pluck(:github_number)
    end

    # A project can switch from fork to upstream PRs. Fork-era runs retain
    # their fork URL, so treating their numbers as upstream PRs would fetch and
    # persist unrelated upstream records when repository numbering diverges.
    # @spec UPSTREAM-PR-005 EAGER-QUEUE-010
    def produced_pull_request_numbers(project, source_issue)
      runs = source_issue.agent_runs.where(goal: "create_pr").where.not(pull_request_number: nil)
      runs = runs.where("pull_request_url LIKE ?", upstream_pull_request_url_pattern(project)) if project.upstream_pr_target?
      runs.pluck(:pull_request_number).uniq
    end

    def upstream_pull_request_url_prefix(project)
      "https://github.com/#{project.upstream_full_name}/pull/"
    end

    def upstream_pull_request_url_pattern(project)
      "#{ActiveRecord::Base.sanitize_sql_like(upstream_pull_request_url_prefix(project))}%"
    end

    def source_issue(issue)
      return issue unless issue.is_pull_request?

      issue.parent_issue || source_issue_from_producing_run(issue) || issue
    end

    # `pull_request_number` alone can collide across repos (see the comment
    # on #missing_pull_request_numbers), so require the persisted
    # `pull_request_url` to match this PR's actual, repo-qualified GitHub URL
    # before treating the run as its producer.
    def source_issue_from_producing_run(pull_request)
      AgentRun.joins(:issue)
        .where(
          project: pull_request.project,
          goal: "create_pr",
          pull_request_number: pull_request.github_number,
          pull_request_url: pull_request.github_url,
          issues: { is_pull_request: false }
        )
        .order(created_at: :asc)
        .first
        &.issue
    end

    # @spec UPSTREAM-PR-002 UPSTREAM-PR-004
    def create_pull_request(client, project, agent_run, issue, pr_body)
      client.create_pull_request(
        pull_request_repository(project),
        base: pull_request_base(client, project),
        head: pull_request_head(project, agent_run.branch_name),
        title: pr_title(agent_run, issue),
        body: pr_body.fetch(:body),
        draft: true
      )
    end

    # Delegates to the project's configured PR target repository: the fork
    # itself for own-repository runs, or the upstream repository for
    # upstream runs. @spec UPSTREAM-ISSUE-003
    def pull_request_repository(project)
      project.pr_target_repository
    end

    def pull_request_head(project, branch_name)
      return branch_name unless project.upstream_pr_target?

      "#{project.owner}:#{branch_name}"
    end

    # The existing-PR lookup filter is always owner-qualified: for local runs
    # the qualified form matches same-repo heads, and for upstream runs it is
    # required to match the cross-repo fork head. A bare branch filter can
    # fail to match an already-open PR, so a retry would attempt a second
    # create, hit the 422 already-exists conflict, and repeat the same
    # failed bare-head lookup instead of reusing the PR.
    def existing_pr_head(project, branch_name)
      "#{project.owner}:#{branch_name}"
    end

    # @spec UPSTREAM-PR-002 UPSTREAM-PR-004
    def pull_request_base(client, project)
      return project.default_branch unless project.upstream_pr_target?

      Rails.cache.fetch([ "upstream-default-branch", project.cache_key_with_version, project.upstream_full_name ], expires_in: 1.hour) do
        client.repository(project.upstream_full_name).default_branch
      end
    rescue GithubClient::ApiError, GithubClient::AuthenticationError, GithubClient::NotFoundError => e
      raise_upstream_permission_error!(project, e)
    end

    def pull_request_client(project)
      return project.client unless project.upstream_pr_target?

      project.git_push_fallback_client || project.client
    end

    # Persist the remote PR identity while holding the source lock. Completion
    # runs after that lock is released, so the reservation closes the interval
    # in which a concurrent branch would otherwise see neither a completed run
    # nor a synced PR record.
    # @spec EAGER-QUEUE-010
    def reserve_pull_request!(agent_run, pr)
      agent_run.update!(pull_request_url: pr.html_url, pull_request_number: pr.number)
    end

    def raise_existing_implementation_pr!(agent_run, pull_request)
      raise Temporalio::Error::ApplicationError.new(
        "Source issue already has open implementation PR ##{pull_request.github_number}",
        type: "ExistingImplementationPullRequest",
        non_retryable: true
      )
    end

    def pr_already_exists_error?(error)
      return false unless error.respond_to?(:status) && error.status == 422

      error.message.to_s.match?(/a pull request already exists|pull request.*already exist/i)
    end

    def upstream_permission_error?(error)
      error.status == 403
    end

    def best_effort(agent_run_id, context: nil)
      yield
    rescue StandardError => e
      logger.warn(
        message: "agent_execution.post_processing_failed",
        agent_run_id: agent_run_id,
        context: context,
        error_class: e.class.name,
        error: e.message
      )
    end

    def reconcile_pull_request(agent_run, client, project, pr, pr_action, pr_body:, issue:, llm_generated_description: false)
      agent_run_id = agent_run.id

      # Best-effort post-processing runs even when cancellation wins the
      # complete! lock, because the GitHub PR already exists at this point.
      if pr_action == "reused"
        best_effort(agent_run_id, context: "refresh_pull_request_body") do
          refresh_pull_request_body(
            client,
            project,
            pr.number,
            source_closure_body(PullRequests::ReviewSurface.call(body: pr.body.to_s, agent_run: agent_run), issue, agent_run)
          )
        end
      end
      if project.upstream_pr_target?
        sync_upstream_pull_request_record(agent_run_id, client, project, pr.number)
      else
        best_effort(agent_run_id, context: "sync_created_pull_request") do
          sync_pull_request_record(client, project, pr.number, sync_implementation_priority: false)
        end
      end
      best_effort(agent_run_id, context: "publish_tdd_test_revision") do
        publish_tdd_test_revision(agent_run, pr.number) if agent_run.tdd_test_writing_phase? && pr_action != "reused"
      end
      best_effort(agent_run_id, context: "add_pr_labels") do
        add_pr_labels(client, project, pr.number, issue: issue)
      end
      best_effort(agent_run_id, context: "log_pr_action") { agent_run.log!("system", "PR #{pr_action}: #{pr.html_url}") }

      best_effort(agent_run_id, context: "structured_log") do
        logger.info(
          message: "agent_execution.pull_request_#{pr_action}",
          agent_run_id: agent_run_id,
          pull_request_url: pr.html_url
        )
      end

      if llm_generated_description
        best_effort(agent_run_id, context: "record_pr_description_metric") do
          record_pr_description_metric(project, pr.number, original_text: pr.body)
        end
      end
    end

    def pr_title(agent_run, issue)
      return "docs: bootstrap LID design tree" if agent_run.lid_planning_goal?
      return create_feature_pr_title(agent_run) if agent_run.create_feature_goal?
      return fallback_custom_prompt_title(agent_run) || "Agent changes" unless issue

      ConventionalCommitTitle.for_issue(issue, project: issue.project, style_key: "pr_title_style").truncate(255)
    end

    def build_pr_body(issue, agent_run, client: nil)
      return normalize_pr_body(build_lid_planning_pr_body(agent_run), issue, agent_run) if agent_run.lid_planning_goal?
      return normalize_pr_body(build_create_feature_pr_body(agent_run), issue, agent_run) if agent_run.create_feature_goal?

      summary = agent_run.agent_summary
      validate_summary_scope(summary, issue, agent_run, client: client)
      description = generate_description(summary, issue, agent_run_id: agent_run.id)
      quality_warnings = quality_warning_section(agent_run)
      lid_coherence = lid_coherence_section(agent_run)

      template = resolve_pr_template(agent_run)
      body = if template
        rendered = render_pr_template(template, issue, agent_run, description, quality_warnings)
        append_coherence_section(rendered, lid_coherence)
      else
        build_default_pr_body(issue, agent_run, description, quality_warnings: quality_warnings, lid_coherence: lid_coherence)
      end
      normalize_pr_body({
        body:,
        llm_generated_description: description.present?
      }, issue, agent_run)
    end

    # Keep source-issue closing syntax as the final body transform. Every PR
    # shape, including goal-specific bodies and review-surface additions, must
    # reflect the authoritative closeout disposition.
    def normalize_pr_body(pr_body, issue, agent_run)
      pr_body.merge(
        body: source_closure_body(
          PullRequests::ReviewSurface.call(body: pr_body.fetch(:body), agent_run: agent_run),
          issue,
          agent_run
        )
      )
    end

    def build_default_pr_body(issue, agent_run, description, quality_warnings: nil, lid_coherence: nil)
      parts = []

      if description.present?
        parts << description
      else
        parts << fallback_body(issue, agent_run)
      end

      if quality_warnings.present?
        parts << ""
        parts << quality_warnings
      end

      if lid_coherence.present?
        parts << ""
        parts << lid_coherence
      end

      if issue
        parts << ""
        parts << "---"
        parts << ""
        parts << "Tracks #{issue_reference(issue, agent_run.project)}"
      end

      parts.join("\n")
    end

    # A bare `#N` reference resolves against the repository the PR is opened
    # in. For upstream runs both the PR and its synced source issue live in
    # the upstream repository, so the reference is qualified with the issue
    # target repository to make the resolution explicit and unambiguous —
    # issue/PR numbers are per-repo, and the fork may hold an unrelated issue
    # with the same number.
    def issue_reference(issue, project)
      return "##{issue.github_number}" unless project.upstream_pr_target?

      "#{project.issue_target_repository}##{issue.github_number}"
    end

    # @spec PARTIAL-CLOSEOUT-029
    def source_closure_body(body, issue, agent_run)
      disposition = PartialCloseouts::SourceClosureDisposition.for(agent_run).fetch("disposition")
      PullRequests::SourceClosureBody.call(body: body, issue: issue, project: agent_run.project, disposition: disposition)
    end

    # Builds a goal-specific PR body for lid_planning runs.
    # Uses the agent summary (which contains the planning analysis)
    # and appends a review checklist for the project owner to verify
    # the inferred LID decisions.
    def build_lid_planning_pr_body(agent_run)
      summary = agent_run.agent_summary
      description = if summary.present?
        generate_description(summary, nil, agent_run_id: agent_run.id) || summary
      end

      body = if description.present?
        description
      else
        [
          "## Summary",
          "",
          "This Planning PR bootstraps the LID design tree from brownfield analysis.",
          ""
        ].join("\n")
      end

      # The LID Planning prompt requires a "Confirm these inferred decisions"
      # checklist in the PR description. generate_description may collapse it
      # from the raw agent summary, so extract it separately and append it
      # when it is missing from the final body.
      checklist = extract_lid_planning_checklist(summary)
      if checklist.present? && !body.include?("Confirm these inferred decisions")
        body = "#{body}\n\n#{checklist}"
      end

      {
        body: body,
        llm_generated_description: false
      }
    end

    # Extracts the "Confirm these inferred decisions" checklist from the raw
    # agent summary. The LID Planning prompt instructs the agent to format
    # each item as a Markdown checkbox with the segment and decision text.
    #
    # Returns the full section (heading + items) as a string, or nil when
    # no checklist can be found.
    def extract_lid_planning_checklist(summary)
      return nil if summary.blank?

      # Match a heading like "## Confirm these inferred decisions" and
      # capture its content through the next same-or-higher-level heading.
      section = summary.match(
        /^\#{1,4}\s*Confirm these inferred decisions\s*$(.+?)(?=^\#{1,4}\s|\z)/mi
      )
      return section[0].strip if section

      # Fallback: the agent may have included checkbox items without an
      # explicit heading. Look for a block of consecutive checkbox lines
      # and wrap them in the expected heading.
      checkbox_block = summary.match(
        /(?:^[-*]\s*\[[ x]\]\s*.+$\n?){1,}/m
      )
      return nil unless checkbox_block

      "## Confirm these inferred decisions\n\n#{checkbox_block[0].strip}"
    end

    def resolve_pr_template(agent_run)
      PrTemplate.resolve(
        project: agent_run.project,
        user: agent_run.settings_user
      )
    rescue StandardError => e
      logger.warn(
        message: "agent_execution.pr_template_resolve_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message
      )
      nil
    end

    def render_pr_template(template, issue, agent_run, description, quality_warnings)
      variables = {
        "description" => description.presence || fallback_description(issue, agent_run),
        "agent_summary" => agent_run.agent_summary.presence || "",
        "branch_name" => agent_run.branch_name.to_s,
        "issue_number" => issue&.github_number.to_s,
        "issue_title" => issue&.title.to_s,
        "issue_url" => issue ? issue_reference(issue, agent_run.project) : "",
        "quality_warnings" => quality_warnings.to_s
      }
      template.render(variables)
    end

    # The coherence soft-block must appear on the PR body regardless of
    # whether the selected template renders {{quality_warnings}} (#3083).
    # Templates that omit that placeholder would otherwise silently drop
    # the coherence section.
    def append_coherence_section(body, lid_coherence)
      return body if lid_coherence.blank?

      "#{body}\n\n#{lid_coherence}"
    end

    def quality_warning_section(agent_run)
      warnings = agent_run.agent_run_logs.system.filter_map do |log|
        metadata = log.metadata || {}
        next unless metadata["event"] == "pre_commit_check"
        next unless metadata["passed"] == false
        next unless metadata["failure_behavior"] == "warn"

        output = quality_warning_output(metadata)
        next if output.blank?

        "- #{output}".strip
      end.uniq
      return if warnings.empty?

      [
        "## Quality Warnings",
        "",
        *warnings
      ].join("\n")
    end

    def quality_warning_output(metadata)
      feedback_errors = Array(metadata.dig("quality_feedback", "errors"))
      return feedback_errors.map { |error| error["message"] || error[:message] }.compact.join("; ") if feedback_errors.any?

      metadata["output_preview"].to_s
    end

    def lid_coherence_section(agent_run)
      Lid::CoherenceSection.render(
        agent_run,
        closing_note: "This run continued intentionally; the checker is advisory, not a hard gate."
      )
    end

    # Deterministic fallback used when the LLM description generator fails or
    # returns nothing. Never uses raw agent stdout — that output may contain
    # debugging commentary, error-chasing notes, or other non-summary text
    # that is unsuitable as a PR description (see PR #2859).
    def fallback_body(issue, agent_run = nil)
      [ "## Summary", "", fallback_description(issue, agent_run) ].join("\n")
    end

    # @spec CHAT-PR-PROPOSAL-006
    def fallback_custom_prompt_title(agent_run)
      prompt = agent_run.custom_prompt.to_s
      explicit_title = prompt[/\b(?:PR|pull request)\s+titled\s+[`"“]([^`"”\n]+)[`"”]/i, 1] ||
        prompt[/\b(?:PR|pull request)\s+titled\s+(.+?)(?:\s+with\b|[.!?]\s*$|\n|$)/i, 1]
      (redact_for_pr_metadata(explicit_title).presence || custom_prompt_excerpt(prompt))
        .to_s.strip.delete_suffix(".").truncate(255).presence
    end

    def fallback_description(issue, agent_run)
      if issue
        reference = agent_run ? issue_reference(issue, agent_run.project) : "##{issue.github_number}"
        [ issue.title, "", "See #{reference} for context." ].join("\n")
      elsif agent_run&.custom_prompt.present?
        custom_prompt_excerpt(agent_run.custom_prompt)
      else
        "This pull request was automatically generated by [Paid](https://github.com/viamin/paid)."
      end
    end

    def custom_prompt_excerpt(prompt)
      excerpt = redact_for_pr_metadata(prompt.to_s.lines.map(&:strip).find(&:present?))
      neutralize_inline_markdown(excerpt).truncate(1_000).presence
    end

    # Prevents prompt content from rendering as active GitHub markdown
    # (tracking images ![alt](url), phishing/[links](url)) when published as
    # a PR body. Targeted at link/image syntax so ordinary prose is unaffected.
    def neutralize_inline_markdown(text)
      text.to_s
        .gsub("![", "! [")
        .gsub("](", "] (")
    end

    def redact_for_pr_metadata(text)
      Knowledge::Redaction::Redactor.call(text: text).clean_text
    end

    def generate_description(summary, issue, agent_run_id:)
      return nil if summary.blank?

      description = Llm::GeneratePrDescription.call(
        agent_summary: summary,
        agent_run: AgentRun.find(agent_run_id),
        issue_title: issue&.title,
        issue_body: issue&.body
      )

      if description.nil?
        logger.warn(
          message: "agent_execution.pr_description_llm_unsuccessful",
          agent_run_id: agent_run_id,
          issue_number: issue&.github_number,
          summary_length: summary.length
        )
      end

      description
    rescue StandardError => e
      logger.warn(
        message: "agent_execution.pr_description_failed",
        agent_run_id: agent_run_id,
        issue_number: issue&.github_number,
        error_class: e.class.name,
        error: e.message
      )
      nil
    end

    # Checks whether the agent summary text plausibly relates to the target
    # issue.  Logs a structured warning when the summary appears to describe
    # a *different* issue — the most visible symptom of cross-run state
    # contamination (see GitHub issue #905).
    #
    # The check is deliberately lightweight (string matching, no LLM call)
    # so it never blocks PR creation.
    def validate_summary_scope(summary, issue, agent_run, client: nil)
      return if summary.blank? || issue.nil?

      issue_number = issue.github_number
      repo_full_name = agent_run.project.full_name

      # Match both bare (#123) and qualified (owner/repo#123) issue references,
      # capturing the optional qualifier so we can discard external-repo refs.
      # The \b anchor before the qualifier (or #) prevents in-token matches
      # like C#123 or abc#456 from being treated as issue references.
      issue_ref_pattern = /(?<!\w)([\w.\-]+\/[\w.\-]+)?#(\d+)\b/

      # Only count a qualified ref (owner/repo#NNN) as "own issue" when the
      # qualifier matches this project's full_name (case-insensitive, since
      # GitHub owner/repo names are case-insensitive).
      mentions_own_issue = summary.scan(issue_ref_pattern).any? { |qualifier, num|
        num.to_i == issue_number &&
          (qualifier.nil? || qualifier.downcase == repo_full_name.downcase)
      } || summary.match?(/\bissue\s+#{Regexp.escape(issue_number.to_s)}\b/i)

      # Extract issue numbers from the summary in a single pass, keeping only
      # bare refs (#NNN) and qualified refs matching this project (owner/repo#NNN).
      # External qualified refs (e.g. rails/rails#1234) are ignored to avoid
      # false mismatch warnings when the same number exists locally.
      referenced_numbers = summary.scan(issue_ref_pattern)
        .filter_map { |qualifier, num| num.to_i if qualifier.nil? || qualifier.downcase == repo_full_name.downcase }
        .to_set
      referenced_numbers.delete(issue_number)

      sibling_numbers = sibling_open_issue_numbers(
        agent_run.project,
        exclude: issue_number,
        candidates: referenced_numbers
      )
      cross_refs = referenced_numbers.intersection(sibling_numbers).to_a.sort

      if cross_refs.any?
        if mentions_own_issue
          # Summary mentions both its own issue and sibling issues. This is
          # likely a legitimate cross-reference, but we log at info level for
          # observability in case it turns out to be partial contamination.
          logger.info(
            message: "agent_execution.summary_cross_references",
            agent_run_id: agent_run.id,
            issue_number: issue_number,
            cross_referenced_issues: cross_refs
          )
        else
          logger.warn(
            message: "agent_execution.summary_scope_mismatch",
            agent_run_id: agent_run.id,
            issue_number: issue_number,
            cross_referenced_issues: cross_refs,
            summary_preview: summary.truncate(200)
          )
          agent_run.log!(
            "system",
            "Warning: agent summary may describe a different issue. " \
            "Expected references to ##{issue_number}, found references to: #{cross_refs.map { |n| "##{n}" }.join(", ")}"
          )
        end
      elsif !mentions_own_issue
        # Second sanity gate (see #905): the summary has no issue cross-refs
        # but also does not mention its own target issue. Check whether the
        # summary content overlaps with the actual diff — if not, the summary
        # likely drifted in from a previous run's scope.
        warn_unless_diff_overlap(summary, agent_run, client, issue_number)
      end
    rescue StandardError => e
      logger.warn(
        message: "agent_execution.summary_scope_check_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message
      )
    end

    # Returns github_numbers of other open issues in the same project,
    # excluding the current issue.
    def sibling_open_issue_numbers(project, exclude:, candidates:)
      return [] if candidates.blank?

      project.issues
        .where(github_state: "open", is_pull_request: false, github_number: candidates)
        .where.not(github_number: exclude)
        .pluck(:github_number)
    end

    # Warns when the summary does not mention its target issue and has no
    # overlap with the files actually changed in this run. This catches the
    # contamination pattern from #905 where content from a previous run's
    # scope (different file/symbol names) drifts in without explicit issue
    # cross-references.
    def warn_unless_diff_overlap(summary, agent_run, client, issue_number)
      changed_files = fetch_changed_files(agent_run, client)
      return if changed_files.nil?

      # Check if any changed file's basename (e.g. "scanner.rb") or full
      # path appears in the summary — a lightweight signal that the summary
      # relates to the actual work done. Basenames shorter than 4 chars are
      # skipped to avoid false matches (e.g. "a.rb" matching any "a").
      has_overlap = changed_files.any? { |path|
        basename = File.basename(path, File.extname(path))
        (basename.length >= 4 && summary.include?(basename)) ||
          summary.include?(path)
      }

      return if has_overlap

      logger.warn(
        message: "agent_execution.summary_scope_mismatch",
        agent_run_id: agent_run.id,
        issue_number: issue_number,
        reason: "no_own_issue_ref_and_no_diff_overlap",
        summary_preview: summary.truncate(200)
      )
      agent_run.log!(
        "system",
        "Warning: agent summary may describe a different issue. " \
        "Summary does not reference ##{issue_number} and has no overlap with changed files."
      )
    end

    # Fetches file paths changed between base and result commits via the
    # GitHub compare API. Returns nil when insufficient data is available
    # (missing SHAs or client), so callers can skip the check gracefully.
    def fetch_changed_files(agent_run, client)
      return nil unless client
      return nil if agent_run.base_commit_sha.blank? || agent_run.result_commit_sha.blank?

      client.compare_changed_files(
        agent_run.project.full_name,
        agent_run.base_commit_sha,
        agent_run.result_commit_sha
      )
    end
    LID_PLANNING_ALLOWED_PATTERNS = [
      %r{\Adocs/},
      %r{\A\.github/copilot-instructions\.md\z},
      %r{\AAGENTS\.md\z},
      %r{\ACLAUDE\.md\z}
    ].freeze

    # Validates that a lid_planning run only touches docs/ and instruction
    # files. The prompt instructs the agent to produce docs-only changes,
    # but this server-side check ensures the PR never contains code edits
    # when the agent strays outside the docs boundary.
    #
    # Raises when non-conforming files are detected or when the changed
    # file list is unavailable (no client or missing commit SHAs). The
    # docs-only contract is server-side enforced; skipping validation
    # because comparison data is unavailable would defeat it.
    #
    # Returns the changed file list so the caller can reuse it for the
    # output-contract check without a second GitHub compare request.
    def validate_lid_planning_changed_files!(agent_run, client)
      changed_files = fetch_changed_files(agent_run, client)
      if changed_files.nil?
        raise "LID planning validation requires changed file data (missing client or commit SHAs)"
      end

      rejected = changed_files.reject { |path| lid_planning_allowed?(path) }
      return changed_files if rejected.empty?

      logger.error(
        message: "agent_execution.lid_planning_allowlist_violation",
        agent_run_id: agent_run.id,
        rejected_files: rejected,
        total_changed: changed_files.size
      )
      agent_run.log!(
        "system",
        "LID planning allowlist violation: #{rejected.to_sentence} " \
        "is outside docs/ and the instruction file. The run is aborted."
      )
      raise "LID planning changed files outside allowlist: #{rejected.join(', ')}"
    end

    # Enforces the positive output contract for a lid_planning run: that the
    # required LID artifact set (HLD, LLDs, EARS, and — for adoption — the
    # ## LID block + arrow index) was actually produced. This is separate from
    # the docs-only allowlist, which only rejects forbidden paths. The
    # contract is run-kind aware (adoption vs refinement).
    #
    # Raises when required artifacts are missing so a run that produces no
    # LID output cannot publish a misleading "Planning PR".
    # @spec LID-RUNS-007
    def enforce_lid_planning_contract!(agent_run, changed_files:)
      result = Lid::PlanningContract.call(agent_run: agent_run, changed_files: changed_files)
      return if result.valid?

      logger.error(
        message: "agent_execution.lid_planning_contract_violation",
        agent_run_id: agent_run.id,
        kind: result.kind,
        missing: result.missing,
        plan_doc_weighted: result.plan_doc_weighted
      )
      agent_run.log!(
        "system",
        "LID planning output contract not met (#{result.kind}): missing #{result.missing.to_sentence}. " \
        "The run is aborted."
      )
      raise "LID planning output contract violated: missing #{result.missing.join(', ')}"
    end

    def lid_planning_allowed?(path)
      LID_PLANNING_ALLOWED_PATTERNS.any? { |pattern| path.match?(pattern) }
    end

    # create_feature runs must only touch docs/rdrs/ paths.
    CREATE_FEATURE_ALLOWED_PATTERNS = [
      %r{\Adocs/rdrs/}
    ].freeze

    # Validates that a create_feature run only touches docs/rdrs/ paths.
    # @spec CREATE-FEATURE-003
    def validate_create_feature_changed_files!(agent_run, client)
      changed_files = fetch_changed_files(agent_run, client)
      if changed_files.nil?
        raise "create_feature validation requires changed file data (missing client or commit SHAs)"
      end

      rejected = changed_files.reject { |path| create_feature_allowed?(path) }
      return changed_files if rejected.empty?

      logger.error(
        message: "agent_execution.create_feature_allowlist_violation",
        agent_run_id: agent_run.id,
        rejected_files: rejected,
        total_changed: changed_files.size
      )
      agent_run.log!(
        "system",
        "create_feature allowlist violation: #{rejected.to_sentence} " \
        "is outside docs/rdrs/. The run is aborted."
      )
      raise "create_feature changed files outside allowlist: #{rejected.join(', ')}"
    end

    # Enforces the positive output contract for a create_feature run: that
    # the required RDR artifact (new RDR with all sections + README index
    # update) was actually produced. Mirrors the lid_planning contract gate.
    # @spec CREATE-FEATURE-003
    def enforce_create_feature_contract!(agent_run, changed_files:, client:)
      contents = fetch_create_feature_file_contents(agent_run, changed_files, client)
      result = Features::RdrContract.call(
        agent_run: agent_run,
        changed_files: changed_files,
        contents: contents
      )
      return if result.valid?

      logger.error(
        message: "agent_execution.create_feature_contract_violation",
        agent_run_id: agent_run.id,
        missing: result.missing
      )
      agent_run.log!(
        "system",
        "create_feature output contract not met: missing #{result.missing.to_sentence}. " \
        "The run is aborted."
      )
      raise "create_feature output contract violated: missing #{result.missing.join(', ')}"
    end

    # Fetches file contents for the RDR docs and README index so the contract
    # can check section presence and index update without a separate pass.
    def fetch_create_feature_file_contents(agent_run, changed_files, client)
      return {} unless client

      rdr_files = changed_files.select { |path| path.match?(%r{\Adocs/rdrs/}) }
      rdr_files.each_with_object({}) do |path, memo|
        memo[path] = client.file_content(agent_run.project.full_name, path: path, ref: agent_run.result_commit_sha) || ""
      rescue => e
        logger.warn(
          message: "agent_execution.create_feature_content_fetch_failed",
          agent_run_id: agent_run.id,
          path: path,
          error: e.message
        )
        memo[path] = ""
      end
    end

    def create_feature_allowed?(path)
      CREATE_FEATURE_ALLOWED_PATTERNS.any? { |pattern| path.match?(pattern) }
    end

    # Validates that a TDD-governed run (test_writing/test_fixing/refactor)
    # only touched files within its phase's write boundary. Raises when
    # forbidden files are detected or when the changed file list is
    # unavailable, mirroring the lid_planning/create_feature guards above —
    # the boundary is server-side enforced, so skipping validation because
    # comparison data is unavailable would defeat it.
    # @spec TDD-GUARD-004
    def validate_tdd_write_guard!(agent_run, client)
      changed_files = fetch_changed_files(agent_run, client)
      if changed_files.nil?
        raise "TDD write guard validation requires changed file data (missing client or commit SHAs)"
      end

      result = Tdd::WriteGuard.call(agent_run: agent_run, changed_files: changed_files)
      return if result.valid?

      logger.error(
        message: "agent_execution.tdd_write_guard_violation",
        agent_run_id: agent_run.id,
        tdd_phase: result.phase,
        forbidden_files: result.forbidden_files,
        total_changed: changed_files.size
      )
      agent_run.log!(
        "system",
        "TDD write guard violation (#{result.phase}): #{result.reason}. " \
        "Forbidden files: #{result.forbidden_files.to_sentence}. The run is aborted."
      )
      raise "TDD write guard violation (#{result.phase}): #{result.forbidden_files.join(', ')}"
    end

    # @spec PROJECT-READINESS-008
    def validate_bootstrap_write_guard!(agent_run, client)
      changed_files = fetch_changed_files(agent_run, client)
      raise "Bootstrap write guard validation requires changed file data (missing client or commit SHAs)" if changed_files.nil?

      result = Projects::Readiness::BootstrapWriteGuard.call(
        changed_files: changed_files,
        readiness_gaps: agent_run.project.active_readiness_gaps
      )
      unless result.valid?
        abort_bootstrap_guard_violation!(agent_run, result.forbidden_files, changed_files, reason: result.reason)
      end

      reject_non_file_bootstrap_entry_points!(agent_run, client, changed_files)
    end

    # Entry scripts admitted by readiness evidence must land at the result
    # commit as regular files. A deleted entry point, or a symlink or
    # directory in its place, is a deterministic guard violation — not a
    # raw GitHub API failure — so the run aborts with the offending paths.
    def reject_non_file_bootstrap_entry_points!(agent_run, client, changed_files)
      entry_points = Projects::Readiness::Detectors.bootstrap_entry_points_for(
        readiness_gaps: agent_run.project.active_readiness_gaps
      )
      changed_entry_points = changed_files.intersection(entry_points)
      return if changed_entry_points.empty?

      modes = client.file_modes(
        agent_run.project.full_name,
        paths: changed_entry_points,
        ref: agent_run.result_commit_sha
      )
      offenders = changed_entry_points.reject { |path| regular_bootstrap_entry_point?(modes[path]) }
      return if offenders.empty?

      reason = "authorized bootstrap entry scripts must be present as regular files"
      abort_bootstrap_guard_violation!(agent_run, offenders, changed_files, reason: reason)
    end

    def regular_bootstrap_entry_point?(mode)
      [ "100644", "100755" ].include?(mode)
    end

    def abort_bootstrap_guard_violation!(agent_run, forbidden_files, changed_files, reason:)
      logger.error(
        message: "agent_execution.bootstrap_write_guard_violation",
        agent_run_id: agent_run.id,
        forbidden_files: forbidden_files,
        total_changed: changed_files.size
      )
      agent_run.log!(
        "system",
        "Bootstrap write guard violation: #{reason}. " \
        "Forbidden files: #{forbidden_files.to_sentence}. The run is aborted."
      )
      raise "Bootstrap write guard violation: #{forbidden_files.join(', ')}"
    end

    def create_feature_pr_title(agent_run)
      brief = agent_run.external_metadata&.dig("feature_brief") || {}
      title = brief["title"].presence || "New feature specification"
      "docs: RDR for #{title}".truncate(255)
    end

    def build_create_feature_pr_body(agent_run)
      brief = agent_run.external_metadata&.dig("feature_brief") || {}
      lines = [ "## Feature Creation RDR", "" ]

      if brief["title"].present?
        lines << "**Feature:** #{brief['title']}"
        lines << ""
      end

      lines << "This PR adds a new RDR (Recommendation Decision Record) specifying the proposed feature, "
      lines << "decomposed into a linked issue tree."
      lines << ""

      if brief["problem"].present?
        lines << "**Problem:** #{brief['problem']}"
        lines << ""
      end

      lines << "Review the RDR document under `docs/rdrs/` for the full specification."

      { body: lines.join("\n"), llm_generated_description: false }
    end


    def inherited_priority_labels(project, issue)
      return [] unless project.inherit_priority_labels?
      return [] if issue.blank? || issue.labels.blank?

      project.priority_labels_among(issue.labels)
    end

    # @spec TDD-PR-001
    def add_pr_labels(client, project, pr_number, issue: nil)
      if project.label_integration_mode == "ignored"
        return
      end

      # @spec UPSTREAM-GATE-006
      return unless project.upstream_feature_enabled?(:upstream_issue_labeling)

      labels = []
      if project.auto_add_labels_enabled?
        labels << project.generated_label_name
        labels << project.automation_label_name
      end
      labels.concat(inherited_priority_labels(project, issue))
      labels.uniq!
      return if labels.empty?

      client.add_labels_to_issue(project.full_name, pr_number, labels)
      merge_local_pr_labels(project, pr_number, labels)
    end

    # @spec TDD-PR-007
    def publish_tdd_test_revision(agent_run, pr_number)
      result = Tdd::PublishTestRevision.call(agent_run: agent_run, pull_request_number: pr_number)
      return if result.success?

      logger.warn(
        message: "tdd.publish_test_revision_failed",
        agent_run_id: agent_run.id,
        pull_request_number: pr_number,
        reason: result.error
      )
    end

    # @spec TDD-PR-001
    def refresh_pull_request_body(client, project, pr_number, body)
      client.update_pull_request(pull_request_repository(project), pr_number, body: body)
      sync_pull_request_record(client, project, pr_number)
    end

    # @spec UPSTREAM-PR-004
    def sync_pull_request_record(client, project, pr_number, sync_implementation_priority: true)
      github_issue = client.issue(pull_request_repository(project), pr_number)
      Issues::UpsertFromGithub.call(
        project: project,
        github_issue: github_issue,
        source: project.upstream_pr_target? ? Issue::UPSTREAM_PULL_REQUEST_SOURCE : Issue::GITHUB_SOURCE,
        sync_implementation_priority: sync_implementation_priority
      )
    rescue GithubClient::ApiError, GithubClient::AuthenticationError, GithubClient::NotFoundError => e
      raise_upstream_permission_error!(project, e)
    end

    # Upstream sync is fail-explicit only for permission-class failures
    # (surfaced as a non-retryable Temporalio::Error::ApplicationError by
    # sync_pull_request_record above). A transient, non-GithubClient failure
    # here (e.g. Faraday::TimeoutError, an ActiveRecord blip) must not raise
    # out of the activity after agent_run.complete! has already persisted —
    # retries short-circuit on agent_run.finished?, so there would be no way
    # to retry the sync. Treat it as best-effort instead: the local Issue row
    # is healed on a later run via reconcile_missing_source_pull_requests!.
    def sync_upstream_pull_request_record(agent_run_id, client, project, pr_number)
      sync_pull_request_record(client, project, pr_number, sync_implementation_priority: false)
    rescue Temporalio::Error::ApplicationError
      raise
    rescue StandardError => e
      logger.warn(
        message: "agent_execution.post_processing_failed",
        agent_run_id: agent_run_id,
        context: "sync_created_pull_request",
        error_class: e.class.name,
        error: e.message
      )
    end

    def merge_local_pr_labels(project, pr_number, labels)
      pull_request = project.issues.find_by(github_number: pr_number, is_pull_request: true)
      return unless pull_request

      pull_request.with_lock do
        merged_labels = (pull_request.labels + labels).uniq
        inherited_priority = project.priority_labels_among(labels).first
        attributes = { labels: merged_labels }
        attributes[:inherited_priority_label] = inherited_priority if inherited_priority
        pull_request.update!(attributes)
      end
    end

    def record_pr_description_metric(project, pr_number, original_text: nil)
      LlmOutputMetrics::Record.call(
        project: project,
        output_type: "pr_description",
        prompt_slug: Llm::GeneratePrDescription::PROMPT_SLUG,
        source_type: "PullRequest",
        source_id: pr_number,
        metadata: { "original_text" => original_text }
      )
    end
  end
end
