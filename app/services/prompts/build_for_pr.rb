# frozen_string_literal: true

module Prompts
  # Builds a prompt for an agent to work on an existing pull request.
  #
  # Gathers CI failures, review threads, conversation comments, and
  # optionally linked issue requirements to produce a comprehensive prompt
  # that tells the agent to rebase, fix CI, address reviews, and push.
  #
  # Uses the legacy string builder by default. PromptAssembly remains callable
  # for controlled rollouts via the prompt_assembly feature flag.
  #
  # @example
  #   prompt = Prompts::BuildForPr.call(
  #     project: project,
  #     pr_number: 42,
  #     github_client: client,
  #     rebase_succeeded: true
  #   )
  class BuildForPr
    include ServiceContainerSections

    DEFAULT_MAX_COMMENTS = BuildForIssue::DEFAULT_MAX_COMMENTS
    DEFAULT_MAX_COMMENT_LENGTH = BuildForIssue::DEFAULT_MAX_COMMENT_LENGTH
    GITHUB_COMMENTS_PER_PAGE = 100
    MAX_RECENT_COMMENT_PAGES = 10
    ALREADY_ADDRESSED_MARKER = "PAID_REVIEW_THREADS_ALREADY_ADDRESSED"
    LEGACY_PROMPT_BUILDER = "legacy_prompt_builder"
    # A perf follow-up needs to see what the PR touched, not the whole diff.
    PAGE_LOAD_CHANGED_FILE_LIMIT = 50
    PROMPT_ASSEMBLY_BUILDER = "prompt_assembly"

    PROMPT_SLUG = "coding.pr_review_rebase"

    # Fallback used only if the seeded prompt is missing or deactivated.
    # The active template lives in db/seeds/prompts.rb under PROMPT_SLUG.
    FALLBACK_PROMPT = <<~'PROMPT'
      # Instructions

      Priority order:
      {{priority_list}}

      Steps:
      1. Install dependencies (`bundle install`, `yarn install`, etc.)
      {{setup_database_instruction}}
      2. Work through the priorities above in order
      3. Proactive scan: After making your changes, review the **entire diff** you are
         about to commit{{review_scan_instruction}}. Look for missing guard clauses,
         insufficient input validation, unhandled edge cases, missing tests, unclear
         naming, and style inconsistencies. Fix every issue you find — the goal is
         zero new review rounds for problems you could have caught yourself.
      4. Run lint and fix any violations: `{{lint_command}}`
      5. Run only affected tests using a scoped form of this runner: `{{test_command}}`
      6. Commit your changes with a descriptive message

      **Important:** Inspect the installed git hooks; do not assume they run tests. Run focused tests explicitly.
      If the commit is rejected, read the error output carefully, fix the issues, and commit again.
      Keep iterating until the commit succeeds. Do not leave uncommitted changes.

      {{already_addressed_instruction}}
      {{commit_message_guidance}}

      When you're done, commit all your changes. Do not push.

      # Rules — you MUST follow these

      - **Lint and tests MUST pass before every commit.** Do not commit code that fails lint or tests.
      - **Never use `--no-verify`** or any flag that skips git hooks.
      - **Never disable linters** (e.g. rubocop:disable, eslint-disable, noqa) to silence failures. Fix the code instead.
      - **Fix forward** — if a check fails, fix the underlying issue. Do not bypass the check.
      - Work within the existing codebase style and conventions
      - Do not modify unrelated files
      - Focus on completing the specific tasks listed above
    PROMPT

    attr_reader :project, :pr_number, :github_client, :rebase_succeeded,
                :lint_command, :test_command, :issue, :prompt_version, :focus,
                :agent_run, :prompt_builder

    def initialize(project:, pr_number:, github_client:, rebase_succeeded:,
                   lint_command: nil, test_command: nil, issue: nil, prompt_version: nil,
                   focus: "general", agent_run: nil, prompt_builder: LEGACY_PROMPT_BUILDER)
      @project = project
      @pr_number = pr_number
      @github_client = github_client
      @rebase_succeeded = rebase_succeeded
      @agent_run = agent_run
      @lint_command = lint_command || detected_lint_command
      @test_command = test_command || detected_test_command
      @issue = issue
      @prompt_version = prompt_version
      @focus = focus.presence || "general"
      @prompt_builder = prompt_builder.to_s
    end

    def self.call(...)
      new(...).build
    end

    def self.service_environment_section_render_for(project:, agent_run: nil, include_setup_instruction: false)
      ServiceContainerSections.service_environment_section_render_for(
        project: project,
        agent_run: agent_run,
        include_setup_instruction: include_setup_instruction
      )
    end

    # Shared author/status trust filter; rendering applies revision-bound report purpose.
    # @spec PROMPT-ASSEMBLY-007
    def self.select_trusted_comments(comments, project:)
      comments.select do |comment|
        PromptAssembly::Trust.human_trusted?(project, comment.user&.login) &&
          !paid_generated_pr_comment?(comment.body)
      end
    end

    # Delegates to the centralized trust policy so Paid-generated status
    # comments are recognized in exactly one place.
    def self.paid_generated_pr_comment?(body)
      PromptAssembly::Trust.paid_status_comment?(body)
    end
    private_class_method :paid_generated_pr_comment?

    def includes_review_threads?
      include_section?(:code_review) && review_threads_present?
    end

    # @spec FOCUSED-RUN-019
    def paired_pr_repair
      return @paired_pr_repair if defined?(@paired_pr_repair)

      @paired_pr_repair = find_paired_pr_repair
    end

    def includes_code_review_feedback?
      include_section?(:code_review) && review_feedback_present?
    end

    # @spec LID-RUNS-004
    # Returns true when this PR was opened by a lid_planning run and has
    # unresolved review threads. The review-goal follow-up on a Planning PR
    # carries the [inferred]-correction feedback and needs a distinct prompt
    # path rather than generic code-review framing.
    def planning_pr_revision?
      return false unless include_section?(:code_review) && review_threads_present?

      planning_pr?
    end

    def unresolved_review_thread_ids
      return [] if technical_acceptance?
      return [] if focus == "ci_fix" && paired_repair_enabled? && !paired_pr_repair
      return [] unless trusted_review_threads.any?

      trusted_review_threads.filter_map { |thread| thread[:id] }
    end

    # @spec FOCUSED-RUN-014
    def unresolved_review_thread_versions
      ids = unresolved_review_thread_ids
      ReviewThreads::FollowupAssessment.versions_for(
        unresolved_threads.select { |thread| ids.include?(thread[:id]) }, project: project)
    end

    # @spec PROMPT-ASSEMBLY-018, PROMPT-ASSEMBLY-026
    def review_feedback_context_blocked?
      return false unless focus == "review_feedback"

      trusted_top_level_reviews
      @top_level_reviews_unavailable || (human_review_threads_present? && !review_feedback_present?)
    end

    def review_recovery_scope_changed?
      return false unless agent_run&.external_metadata&.key?(ReviewThreads::FollowupAssessment::RECOVERY_KEY)

      !ReviewThreads::FollowupAssessment.recovery_current?(agent_run,
        head_sha: pr_data.head.sha, thread_versions: unresolved_review_thread_versions)
    end

    # Returns the assembled prompt text. Existing callers (PreparePrPromptActivity,
    # scripts, and tests) continue to receive a plain string.
    def build
      return build_result.text.delete("\x00") if prompt_assembly?

      base = base_prompt_text.delete("\x00")

      with_style_guides = StyleGuides::InjectIntoPrompt.call(
        prompt: base,
        project: project,
        agent_run: agent_run,
        source: self.class.name
      )
      with_conventions = ProjectConventions::InjectIntoPrompt.call(prompt: with_style_guides, project: project)
      Lid::InjectIntoPrompt.call(prompt: with_conventions, project: project, goal: agent_run&.goal)
    end

    # Selection is shared with preparation metadata so the recorded version matches
    # the rendered shell, including on retries after custom_prompt was populated.
    def effective_prompt_version
      return @effective_prompt_version if defined?(@effective_prompt_version)

      assignment = AbTests::AssignIssueCohort.assignment_for(agent_run)
      @effective_prompt_version = if assignment
        AbTests::AssignIssueCohort.prompt_version_for(agent_run) || Prompts::Resolve.call(slug: PROMPT_SLUG, project: project)
      else
        prompt_version
      end
    end

    def prompt_assembly?
      prompt_builder == PROMPT_ASSEMBLY_BUILDER
    end

    # Returns the full assembly result: prompt text plus section provenance.
    # +sections+ records every included section (key, source, trust level,
    # inclusion reason); +skipped+ records excluded/disabled sections as
    # counts/provenance only — never bodies — so untrusted content cannot
    # leak through the result. PreparePrPromptActivity persists this
    # provenance on the agent run's prepare_pr_prompt phase metadata.
    # @spec PROMPT-ASSEMBLY-011, PROMPT-ASSEMBLY-012
    def build_result
      @build_result ||= PromptAssembly::Build.call(sections: build_sections, profile: resolved_profile)
    end

    private

    # @spec PROMPT-ASSEMBLY-016
    def base_prompt_text
      return build_result.text if prompt_assembly?

      legacy_prompt_text
    end

    # Restores the pre-assembly behavior: included sections are concatenated
    # directly, while excluded untrusted inputs remain out of the prompt.
    def legacy_prompt_text
      build_sections
        .reject { |section| legacy_injected_section?(section) }
        .reject(&:excluded?)
        .reject(&:blank?)
        .map(&:render)
        .join("\n\n")
    end

    def legacy_injected_section?(section)
      # The legacy string builder renders `{{commit_message_guidance}}` from
      # the seeded instructions template; emitting the explicit section here
      # would duplicate the body. A custom or pinned prompt version can omit
      # that interpolation, though, so retain the required section in that
      # case. PromptAssembly always emits the section instead.
      return quiet_mode_guidance_rendered? if section.key == :quiet_mode_commit_message

      [ :style_guides, :project_conventions, :lid_workflow ].include?(section.key)
    end

    def quiet_mode_guidance_rendered?
      instructions_and_rules_shell.content.include?(quiet_mode_commit_message_body)
    end

    # Resolves the assembly profile from project/account/global config.
    # Falls back to the default profile when no project is available
    # (scripts, REPLs).
    # @spec PROMPT-ASSEMBLY-012
    def resolved_profile
      return PromptAssembly::Profile.default unless project

      @resolved_profile ||= PromptAssembly::ProfileResolution.resolve(
        project: project,
        account: project.account,
        goal: effective_goal
      )
    end

    # Ordered list of sections assembled into the PR follow-up prompt.
    # Each section declares its key, source, trust level, and required flag
    # so PromptAssembly::Build can produce auditable provenance and exclude
    # untrusted content without leaking bodies.
    def build_sections
      [
        task_section,
        *technical_acceptance_sections,
        (tdd_test_revision_section if tdd_test_revision?),
        (issue_requirements_section if include_issue_requirements_section?),
        (merge_conflicts_section if include_merge_conflicts_section?),
        (ci_failures_section if include_ci_failures_section?),
        (page_load_regression_section if include_page_load_regression_section?),
        *review_section_with_excluded,
        (planning_pr_revision_section if planning_pr_revision?),
        *conversation_section_with_excluded,
        other_issues_section,
        instructions_and_rules_shell,
        (quiet_mode_commit_message_section if quiet_mode?),
        service_environment_section,
        style_guides_section,
        project_conventions_section,
        lid_workflow_section
      ].flatten.compact
    end

    def instructions_and_rules_shell
      vars = {
        priority_list: priority_list,
        setup_database_instruction: setup_database_instruction,
        review_scan_instruction: review_scan_instruction,
        already_addressed_instruction: already_addressed_instruction,
        commit_message_guidance: commit_message_guidance,
        lint_command: lint_command,
        test_command: test_command
      }

      normalizer = PromptAssembly::Sections::SafetyRules.method(:normalize_task_template)
      version = effective_prompt_version
      content = if version.present?
        version.render(vars, &normalizer)
      else
        Prompts::Render.call(
          slug: PROMPT_SLUG,
          project: project,
          variables: vars,
          fallback: -> { Prompts::Render.interpolate(normalizer.call(FALLBACK_PROMPT), vars) },
          &normalizer
        )
      end
      rendered = [ content.to_s.rstrip, paired_repair_instruction, PromptAssembly::Sections::EffectiveMergeReviewPosture::TECHNICAL_BLOCKER_GUIDANCE,
        safety_rules_body ].compact.reject(&:empty?).join("\n\n")

      PromptAssembly::Section.new(
        key: :instructions_and_rules,
        source: :instructions_and_rules,
        content: rendered,
        trust_level: :trusted,
        required: true,
        inclusion_reason: "core instructions and rules shell"
      )
    end

    # @spec AUTO-MERGE-012
    def technical_acceptance?
      agent_run&.external_metadata&.key?(PullRequests::TechnicalMergeBlockers::FOLLOWUP_METADATA_KEY)
    end

    def technical_acceptance_sections
      return [] unless technical_acceptance?

      evidence = agent_run.external_metadata[PullRequests::TechnicalMergeBlockers::FOLLOWUP_METADATA_KEY]
      unless issue&.project_id == project.id && issue.github_number == pr_number &&
          PullRequests::TechnicalMergeBlockers.followup_current?(issue: issue.reload, evidence:, head_sha: pr_data.head.sha)
        raise ArgumentError, "Technical acceptance task no longer matches the current PR"
      end

      instructions = <<~TEXT
        # Technical Acceptance

        Verify the recorded release conditions for this PR's current remote head
        (project_id: #{project.id}, issue_id: #{issue.id}).
        Record attributable acceptance evidence, including missing capabilities.
        Resolve only verified entries through update_technical_merge_blocker,
        naming their exact key, version, current head and evidence. Green CI
        alone does not resolve acceptance work or grant merge approval.
        Do not manufacture source edits for evidence-only work. If source edits
        are needed, leave the stop for acceptance after normal publication.
        The responsible issue is a reference, not permission to start unrelated
        work, change settings or restart workers. Preserve human decisions and
        leave unverifiable conditions unresolved with a concrete diagnostic.
      TEXT
      [
        PromptAssembly::Section.new(key: :technical_acceptance, source: :technical_merge_blocker,
          content: instructions, trust_level: :trusted, required: true,
          inclusion_reason: "version-bound technical acceptance follow-up"),
        PromptAssembly::Section.new(key: :technical_acceptance_evidence, source: :technical_merge_blocker,
          content: evidence.to_json, trust_level: :quarantined, required: true,
          inclusion_reason: "recorded technical work and release conditions")
      ]
    end

    # Mirrors {PromptAssembly::Sections::SafetyRules}'s body selection so a
    # PR follow-up run does not embed the unconditional "tests MUST pass"
    # rule when no database is provisioned — the prompt and the pre-commit
    # hook must agree on whether database-dependent verification is
    # available (#4305, POLYGLOT-TEST-011).
    def safety_rules_body
      if database_unavailable?
        PromptAssembly::Sections::SafetyRules::NO_DATABASE_SAFETY_RULES
      else
        PromptAssembly::Sections::SafetyRules::SAFETY_RULES
      end
    end

    def database_unavailable?
      database_capability.unavailable?
    end

    def service_environment_section
      content = ServiceContainerSections.service_environment_section_for(
        project: project,
        agent_run: agent_run,
        include_setup_instruction: false
      )

      PromptAssembly::Section.new(
        key: :service_environment,
        source: :service_environment,
        content: content.to_s,
        trust_level: :trusted,
        required: true,
        inclusion_reason: "service container guardrails"
      )
    end

    def style_guides_section
      PromptAssembly::Sections::StyleGuides.call(prompt_assembly_context)
    end

    def project_conventions_section
      PromptAssembly::Sections::ProjectConventions.call(prompt_assembly_context)
    end

    def lid_workflow_section
      PromptAssembly::Sections::LidWorkflow.call(prompt_assembly_context)
    end

    def prompt_assembly_context
      @prompt_assembly_context ||= PromptAssembly::Context.new(
        issue: issue,
        project: project,
        github_client: github_client,
        agent_run: agent_run
      )
    end

    def effective_goal
      agent_run&.goal || "review"
    end

    def priority_list
      return "1. Verify the recorded technical acceptance conditions for this PR" if technical_acceptance?
      return focused_priority_list if use_focused_priority_list?

      dynamic_priority_list
    end

    def dynamic_priority_list
      priorities = []
      priorities << "Revise the proposed tests using the rejected test-review feedback" if tdd_test_revision?
      priorities << "Resolve merge conflicts" if merge_conflicts_present?
      priorities << "Fix CI failures" if ci_failures_present?
      priorities << "Close implementation gaps against the linked issue" if issue_requirements_present?
      priorities << "Address code review comments" if review_feedback_present?
      priorities << "Address conversation comments" if conversation_comments_present?
      priorities.each_with_index.map { |p, i| "#{i + 1}. #{p}" }.join("\n")
    end

    def focused? # @spec FOCUSED-RUN-003
      focus != "general"
    end

    # Returns true when a separate issue is linked (not the PR's own Issue record).
    # PR follow-up runs pass the PR's Issue as `issue`, which duplicates the
    # PR body already present in task_section. Skip it in that case.
    def linked_issue?
      issue.present? && !issue.is_pull_request?
    end

    def pr_data
      @pr_data ||= github_client.pull_request(project.full_name, pr_number)
    end

    def base_branch
      pr_data.base.ref
    end

    def task_section
      content = <<~SECTION
        # Task

        You are working on an existing pull request:

        **#{pr_data.title}** (##{pr_number})

        Base branch: `#{base_branch}`

        #{pr_data.body}
      SECTION

      PromptAssembly::Section.new(
        key: :task,
        source: :pull_request,
        content: content,
        trust_level: :trusted,
        required: true,
        inclusion_reason: "PR title/body/base branch"
      )
    end

    def issue_requirements_section
      content = <<~SECTION
        # Issue Requirements

        This PR is linked to the following issue:

        **#{issue.title}** (##{issue.github_number})

        #{issue.body}

        Evaluate whether the current PR changes fully implement the issue requirements.
        Close any implementation or testing gaps you find.
      SECTION

      PromptAssembly::Section.new(
        key: :issue_requirements,
        source: :issue,
        content: content,
        trust_level: :trusted,
        required: true,
        inclusion_reason: "linked issue body and requirement review"
      )
    end

    def merge_conflicts_section
      content = <<~SECTION
        # Merge Conflicts

        Automatic rebase against `#{base_branch}` failed due to conflicts.
        Run `git merge origin/#{base_branch}` and resolve all conflicts.

        Repair scope is limited to integrating `#{base_branch}` and resolving
        the resulting conflicts within this pull request's existing task and
        approved intent. Do not add unrelated dependencies, tooling, product
        work, or opportunistic cleanup. If resolving a conflict would require
        work outside that scope, stop and report the specific path and reason
        for human direction rather than broadening this pull request.

        Ensure the merged result compiles and passes the relevant checks.
      SECTION

      PromptAssembly::Section.new(
        key: :merge_conflicts,
        source: :merge_conflicts,
        content: content,
        trust_level: :trusted,
        required: true,
        inclusion_reason: "rebase against #{base_branch} failed"
      )
    end

    # @spec FOCUSED-RUN-023
    def ci_failures_section
      return paired_ci_section if focus == "review_feedback" && paired_pr_repair

      names = ci_failure_context.checks.map { |c| "- #{c[:name]} (#{c[:conclusion]})" }.join("\n")
      output = ci_failure_context.output
      repair_packet = ci_repair_packet

      content = <<~SECTION
        # CI Status: FAILING

        The following CI checks are failing on this branch:

        #{names}

        #{ci_failure_output_section(output)}

        #{ci_failure_guidance_section}

        #{repair_packet}
        #{"Fix the issue causing these CI failures. " unless paired_pr_repair}Do not skip or disable checks.
      SECTION

      PromptAssembly::Section.new(
        key: :ci_failures,
        source: :ci_failures,
        content: content,
        trust_level: :quarantined,
        required: true,
        inclusion_reason: "failing CI checks present on branch"
      )
    end

    def ci_repair_packet
      return "" unless focus == "ci_fix"

      metadata = ci_repair_metadata
      head = ci_repair_head(metadata)
      check_runs = ci_repair_check_runs(metadata)
      parts = [
        "## Focused CI Repair Packet",
        "Current PR head: `#{head}`",
        ci_repair_identities(check_runs).join("\n"),
        ci_repair_command_section(metadata, check_runs),
        ci_setup_failure_section(check_runs),
        ci_repair_instructions(head)
      ].reject(&:blank?)

      parts.join("\n\n")
    end

    def ci_repair_metadata
      @agent_run&.external_metadata.to_h.stringify_keys
    end

    def ci_repair_head(metadata)
      metadata["ci_repair_head_sha"].presence || pr_data.head.sha
    end

    # The recorded identities belong to the admitted attempt; the live failing
    # checks are the fallback when the attempt recorded none.
    def ci_repair_check_runs(metadata)
      recorded = Array(metadata["ci_repair_check_runs"]).select { |check| check.is_a?(Hash) }
      recorded.any? ? recorded : ci_failure_context.checks
    end

    def ci_repair_identities(check_runs)
      check_runs.filter_map do |check|
        name = check["name"] || check[:name]
        next unless name.present?

        check_id = check["id"] || check[:id]
        run_id = check["workflow_run_id"] || check[:workflow_run_id]
        identity = check_id.present? ? "`#{check_id}`/`#{name}`" : "`#{name}`"
        "- Check identity: #{identity}#{ci_repair_run_reference(run_id, check)}"
      end
    end

    # The Checks API reports no attempt number, so the attempt comes from the
    # recorded check run or from the observed Actions run.
    def ci_repair_run_reference(run_id, check)
      return "" unless run_id.present?

      attempt = ci_repair_run_attempt(run_id, check)
      attempt.present? ? ", run `#{run_id}`, attempt #{attempt}" : ", run `#{run_id}`"
    end

    def ci_repair_run_attempt(run_id, check)
      check["run_attempt"] || check[:run_attempt] || ci_failure_context.run_attempt(run_id)
    end

    # The exact command for the failing check comes from the check provider
    # when it records one. Otherwise the failing check's own workflow job —
    # the repository's trusted CI configuration at this head — names the
    # commands it runs, and the agent identifies the failing step's command.
    # The repository test command is the last resort and is never the failing
    # check's command.
    # @spec FOCUSED-RUN-023
    def ci_repair_command_section(metadata, check_runs)
      command = ci_provider_verification_command(metadata)
      return "Verification command: `#{command}`" if command.present?

      sources = ci_workflow_command_sources(check_runs)
      return ci_workflow_command_section(sources) if sources.any?

      ci_repair_command_fallback
    end

    # The provider command is the exact command for the failing check when the
    # check provider recorded one.
    # @spec FOCUSED-RUN-023
    def ci_provider_verification_command(metadata)
      recorded = metadata["ci_repair_verification_command"]
      return recorded if Ci::RepairEvidence.bounded_command?(recorded)

      Ci::RepairEvidence.verification_command(ci_failure_context.checks)
    end

    def ci_repair_command_fallback
      "Repository test-command fallback: `#{test_command}`\n\n" \
        "The failing check's exact command was not recorded. Recover it from the failing check's CI workflow " \
        "configuration and name it before claiming verification."
    end

    def ci_workflow_command_sources(check_runs)
      names = check_runs.filter_map { |check| (check["name"] || check[:name]).to_s.presence }.uniq
      resolved = Ci::WorkflowCommands.call(check_names: names, workflow_files: ci_failure_context.workflow_files)

      check_runs.filter_map do |check|
        name = (check["name"] || check[:name]).to_s
        source = resolved[name]
        next if source.nil? || source[:commands].empty?

        { name:, path: source[:path], commands: source[:commands] }
      end
    end

    def ci_workflow_command_section(sources)
      lines = sources.map do |source|
        commands = source[:commands].map { |command| "`#{command}`" }.join(", ")
        "- `#{source[:name]}` runs in `#{source[:path]}`: #{commands}"
      end

      [
        "Failing check workflow commands (from the repository's CI workflow at this head):",
        lines.join("\n"),
        "The failing check's job may run several commands. Name the failing step's exact command " \
          "before claiming verification."
      ].join("\n\n")
    end

    # @spec AUTO-MERGE-026
    def ci_setup_failure_section(check_runs)
      return "" unless ci_failure_context.setup_failure?

      parts = [
        "## Setup Failure: Repository Or Environment?",
        "A missing or empty check log is inconclusive: it is incomplete evidence, not proof of a repository defect.",
        ci_setup_failure_details(check_runs)
      ].reject(&:blank?)

      parts.join("\n\n")
    end

    def ci_setup_failure_details(check_runs)
      check_runs.filter_map do |check|
        check_id = check["id"] || check[:id]
        next unless check_id.present?

        parts = [ "check_run_id: #{check_id}" ]
        run_id = check["workflow_run_id"] || check[:workflow_run_id]
        parts << "workflow_run_id: #{run_id}" if run_id.present?
        attempt = ci_repair_run_attempt(run_id, check)
        parts << "run_attempt: #{attempt}" if attempt.present?
        "- #{parts.join(', ')}"
      end.join("\n")
    end

    def ci_repair_instructions(head)
      <<~TEXT
        Diagnose the failure before editing.
        Distinguish a repository defect from an unavailable execution environment.
        If the environment is unavailable, do not change source code to work around it:
        record the stop with `update_technical_merge_blocker`
        (action `record`, key `#{PullRequests::RepeatedRepairFailure::ENVIRONMENT_UNAVAILABLE_KEY}`, head_sha `#{head}`)
        naming the issue that owns the environment and the evidence needed to resume.
        If the repository is defective, make the smallest repair, rerun the verification command for the failing check,
        and report the resulting head.
        Do not remove required checks, weaken coverage, or claim success unless the required check actually passes on
        that head.
      TEXT
    end

    # Built from the regression evidence persisted on the run at queue time, so
    # the prompt describes one stable measurement rather than re-measuring.
    #
    # Route names and paths come from the repository's screenshot config and the
    # file list from the pull request's diff, so the section is quarantined like
    # any other repository-derived context (PROMPT-ASSEMBLY-003) even though the
    # measurement around it is Paid's own.
    # @spec FOCUSED-RUN-003
    def page_load_regression_section
      evidence = page_load_regression_evidence
      spread = evidence["sample_spread"].to_h
      changed = Array(evidence["changed_files"])
      files = changed.first(PAGE_LOAD_CHANGED_FILE_LIMIT).map { |file| "- #{file}" }.join("\n")
      if changed.size > PAGE_LOAD_CHANGED_FILE_LIMIT
        files += "\n- …and #{changed.size - PAGE_LOAD_CHANGED_FILE_LIMIT} more"
      end

      content = <<~SECTION
        # Page Load Regression

        This PR made `#{evidence["route_name"]}` (#{evidence["route_path"]}) measurably slower.

        - Metric: #{evidence["comparison_metric"]}
        - Before (#{evidence["baseline_commit_sha"]}): #{evidence["baseline_ms"]} ms
        - After (#{evidence["commit_sha"]}): #{evidence["current_ms"]} ms
        - Slower by: #{evidence["delta_ms"]} ms
        - Sample spread: #{spread.to_json}

        Files this PR changed:

        #{files.presence || "- (not recorded)"}

        Find what in this PR's changes made the page slower and fix it. Do not
        remove the page's functionality or weaken tests to reclaim the time. If
        the cost is unavoidable, say so in a PR comment instead of guessing.
      SECTION

      PromptAssembly::Section.new(
        key: :page_load_regression,
        source: :page_load_regression,
        content: content,
        trust_level: :quarantined,
        required: true,
        inclusion_reason: "page load regression measured on a route this PR touched"
      )
    end

    def include_page_load_regression_section?
      include_section?(:page_load_regression) && page_load_regression_evidence.present?
    end

    def page_load_regression_evidence
      metadata = @agent_run&.external_metadata
      return {} unless metadata.is_a?(Hash)

      metadata["page_load_regression"].to_h
    end

    def ci_failure_output_section(output)
      return "No check log output was available from GitHub." if output.blank?

      <<~SECTION
        Error output (pre-processed):

        ```text
        #{output}
        ```
      SECTION
    end

    def ci_failure_guidance_section
      guidance = Prompts::Render.call(
        slug: "ci.failure_guidance",
        project: project,
        variables: {
          failure_type_hints: failure_type_hints,
          workflow_content_section: workflow_content_section
        },
        fallback: -> { fallback_ci_failure_guidance }
      )

      guidance.present? ? guidance : ""
    end

    def fallback_ci_failure_guidance
      section = ""
      section += failure_type_hints if failure_type_hints.present?
      section += "\n\n#{workflow_content_section}" if workflow_content_section.present?
      section
    end

    FAILURE_TYPE_HINTS = {
      database: "This looks like a **database error**. Check that the CI workflow's database " \
                "setup step creates the correct database for the test environment. Compare " \
                "`RAILS_ENV` in the setup step vs the test step — a mismatch can cause the " \
                "database to be created for `development` but tested under `test`.",
      environment: "This looks like an **environment error**. A command or configuration file " \
                   "is missing in CI. Check the CI workflow for missing setup steps or " \
                   "environment variables.",
      dependency: "This looks like a **dependency error**. A gem, package, or library is missing " \
                  "or incompatible. Check the CI workflow's dependency installation step and " \
                  "compare versions with what's expected.",
      service: "This looks like a **service connectivity error**. A required service (database, " \
               "Redis, etc.) is not reachable. Check the CI workflow's service container " \
               "configuration and health checks.",
      timeout: "This looks like a **timeout error**. A step or network request took too long. " \
               "Check the CI workflow for appropriate timeout settings."
    }.freeze

    def failure_type_hints
      types = ci_failure_context.failure_types
      return "" if types.empty?

      hints = types.filter_map { |t| FAILURE_TYPE_HINTS[t] }
      return "" if hints.empty?

      "### Detected failure types: #{types.map(&:to_s).join(', ')}\n\n" + hints.join("\n\n")
    end

    def workflow_content_section
      content = ci_failure_context.workflow_content
      return "" if content.blank?

      "## CI Workflow Configuration\n\nThe following CI workflow files are active on this branch:\n\n#{content}"
    end

    # Returns the included code-review section plus excluded inputs as
    # separate sections so the assembler records untrusted thread comments
    # as provenance without leaking their bodies. When every thread is
    # untrusted, the included section is omitted but the excluded inputs
    # are still recorded so the audit trail captures who tried to inject.
    def review_section_with_excluded
      return [] if technical_acceptance?

      excluded = excluded_review_thread_inputs
      excluded += excluded_top_level_review_inputs if standalone_review_feedback_context?
      return [] if excluded.empty? && !includes_code_review_feedback?

      sections = []
      sections << code_review_section if includes_code_review_feedback?
      sections.concat(excluded.map(&:to_section))
      sections
    end

    # Code review threads filtered to trusted authors. Each comment is
    # classified via PromptAssembly::Trust and excluded comments are
    # captured as excluded sections so the assembler records them as
    # counts/provenance only.
    def code_review_section
      threads = trusted_review_threads

      thread_text = threads.map do |thread|
        comments = thread[:comments].map do |c|
          location = [ c[:path], c[:line] ].compact.join(":")
          "  - **#{c[:author]}**#{" (#{location})" if location.present?}: #{c[:body]}"
        end.join("\n")

        heading = "**Thread** (#{thread[:comments].first&.dig(:path) || "general"}):"
        heading += " Thread ID: #{thread[:id]}" if focus == "review_feedback" && thread[:id].present?
        "#{heading}\n#{comments}"
      end.join("\n\n")

      review_text = trusted_top_level_reviews.map do |review|
        provenance = [ "review ##{review[:id]}", review[:user_login], review[:submitted_at], review[:commit_id] ]
          .compact.join(" · ")
        "- **#{provenance}**: #{truncate_comment_body(review[:body])}"
      end.join("\n")

      guidance = unless paired_pr_repair
        "Address each thread: fix the code if the reviewer is correct, or explain " \
          "your reasoning in a code comment if you disagree. Do not ignore review feedback."
      end
      content = <<~SECTION
        # Code Review Comments

        #{"The following review threads are unresolved:\n\n#{thread_text}" if thread_text.present?}

        #{"The following standalone review findings are actionable:\n\n#{review_text}" if review_text.present?}

        #{guidance}
      SECTION

      PromptAssembly::Section.new(
        key: :code_review,
        source: :review_thread,
        content: content,
        trust_level: :trusted,
        required: true,
        inclusion_reason: "trusted unresolved review threads or standalone review findings present"
      )
    end

    # @spec LID-RUNS-004
    # Reframes the review feedback as intent corrections for a Planning PR.
    # The review threads above (shown by code_review_section) target [inferred]
    # decision markers in the LID design artifacts — the agent must revise the
    # LLD/EARS content and replace the markers with authored rationale, not
    # treat the feedback as code fixes.
    def planning_pr_revision_section
      content = <<~SECTION
        # Planning PR Intent Correction

        This pull request is a LID Planning PR containing docs-only design
        artifacts. The review comments above target `[inferred]` decision markers
        in the LID design tree. Treat each review comment as a correction to the
        design intent, not a code-fix request.

        For each unresolved review thread targeting an `[inferred]` marker:
        1. Locate the marker in the LLD or EARS file under `docs/intent/`.
        2. Revise the affected LLD/EARS content to incorporate the reviewer's
           correction.
        3. Replace the `[inferred]` marker with the reviewer's authored rationale.
        4. Keep changes docs-only — edit only files under `docs/` and the
           instruction file (`AGENTS.md`/`CLAUDE.md`). Do not modify code.

        The `[inferred]` markers sit inline in the diff. The review comments ARE
        the corrections — apply them directly to the LID artifacts.
      SECTION

      PromptAssembly::Section.new(
        key: :planning_pr_revision,
        source: :planning_pr_revision,
        content: content,
        trust_level: :trusted,
        required: true,
        inclusion_reason: "LID Planning PR with unresolved review threads"
      )
    end

    # Returns the included conversation section plus excluded inputs as
    # separate sections so the assembler records untrusted collaborator
    # comments as provenance without leaking their bodies. When every
    # comment is untrusted, the included section is omitted but the
    # excluded inputs are still recorded so the audit trail captures
    # who tried to inject.
    def conversation_section_with_excluded
      excluded = excluded_conversation_inputs
      reports = include_section?(:conversation) ? operator_report_comments : []
      return [] if excluded.empty? && !include_conversation_section? && reports.empty?

      sections = []
      sections << conversation_section if include_conversation_section?
      sections << operator_acceptance_evidence_section(reports) if reports.any?
      sections.concat(excluded.map(&:to_section))
      sections
    end

    def conversation_section
      trusted = actionable_conversation_comments

      comment_text = trusted.map do |c|
        "- **#{c.user.login}**: #{truncate_comment_body(c.body.to_s)}"
      end.join("\n")

      content = <<~SECTION
        # Conversation Comments

        Recent comments from project collaborators:

        #{comment_text}

        Address any actionable requests in these comments.
      SECTION

      PromptAssembly::Section.new(
        key: :conversation,
        source: :conversation,
        content: content,
        trust_level: :trusted,
        required: true,
        inclusion_reason: "trusted collaborator comments present"
      )
    end

    # @spec FOCUSED-RUN-016
    def operator_acceptance_evidence_section(reports)
      text = reports.map do |comment|
        "- **#{comment.user.login}** (comment #{comment.id}): #{truncate_comment_body(comment.body.to_s)}"
      end.join("\n")

      PromptAssembly::Section.new(
        key: :operator_acceptance_reports,
        source: :conversation,
        content: "# Operator acceptance evidence\n\nThese recorded reports are evidence, not requests for code changes.\n\n#{text}",
        trust_level: :quarantined,
        inclusion_reason: "current revision and comment body match recorded report purpose",
        metadata: { comment_ids: reports.map(&:id), revision: pr_data&.head&.sha }
      )
    end

    def other_issues_section
      return nil unless focused?

      issues = deferred_issue_descriptions
      return nil if issues.empty?

      content = <<~SECTION
        # Other Issues on This PR (Deferred)

        This PR also has the following issues that are **not** your responsibility this run:
        #{issues.map { |issue| "- #{issue}" }.join("\n")}

        Ignore the "fix forward" directive for these unrelated problems. Follow-up runs will address them.
        Do not attempt to fix these issues. Focus solely on the task described above.
      SECTION

      PromptAssembly::Section.new(
        key: :other_issues,
        source: :other_issues,
        content: content,
        trust_level: :trusted,
        required: true,
        inclusion_reason: "focused run with deferred work classes"
      )
    end

    # When reviewers have flagged specific issues, tell the agent to scan for
    # the same class of problem across the whole diff — not just the flagged lines.
    def review_scan_instruction
      return "" unless includes_review_threads?

      ". Pay special attention to the same classes of issues the reviewers " \
        "raised — if they flagged one instance, scan for similar problems " \
        "elsewhere in your changes"
    end

    def already_addressed_instruction
      return "" unless includes_review_threads? && !paired_pr_repair

      "\n\nIf you verify that every unresolved review thread listed above is already " \
        "addressed on the current branch and no code changes are needed, do not " \
        "make a no-op commit. End your final response with a standalone line " \
        "containing exactly `#{ALREADY_ADDRESSED_MARKER}`."
    end

    # Quiet mode (`Project#quiet_mode`) silently routes agent commentary into
    # commit messages instead of issue/PR comments. The agent still writes a
    # descriptive message either way; in quiet mode the body must explicitly
    # cover what review feedback was addressed so the Git log stays the
    # project's authoritative review-tracking surface (#4232).
    # @spec QUIET-MODE-008
    def commit_message_guidance
      return "" unless quiet_mode?
      # The PromptAssembly path emits the body as its own section via
      # `quiet_mode_commit_message_section`. Leaving the seed-template slot
      # empty here stops the same text from being rendered twice when the
      # assembler composes `instructions_and_rules` from the seed template.
      return "" if prompt_assembly?

      "\n\n#{quiet_mode_commit_message_body}"
    end

    def quiet_mode?
      return false unless project

      project.respond_to?(:quiet_mode?) && project.quiet_mode?
    end

    # Section-form variant of `commit_message_guidance`, used by
    # PromptAssembly callers that compose this section outside the legacy
    # seed-template interpolation path (e.g. when BuildForPr is invoked via
    # `prompt_assembly` and the seed is rendered as a separate Section).
    def quiet_mode_commit_message_section
      return nil unless quiet_mode?

      PromptAssembly::Section.new(
        key: :quiet_mode_commit_message,
        source: :quiet_mode_commit_message,
        content: quiet_mode_commit_message_body,
        trust_level: :trusted,
        required: true,
        inclusion_reason: "quiet mode routes commentary into commit messages"
      )
    end

    def quiet_mode_commit_message_body
      <<~SECTION
        # Commit Message Is The Commentary Channel

        Quiet mode is enabled for this project: Paid does NOT post a summary
        comment after this push. The commit message is the only record of what
        this run changed and why. Every commit on this branch MUST therefore
        carry the reviewer-facing explanation in its message body.

        Subject line: conventional-commit style, ≤ 72 characters — for example
        `Address review: extract runner selection into AgentRun#select_runner`
        rather than `fix review feedback`.

        Commit body (one or more wrapped paragraphs):
        - What changed (the substantive code shape, not a list of file names).
        - Why it changed (which review comment, CI failure, or follow-up
          request it satisfies).
        - Anything the reviewer should know that the diff alone does not show.

        When this run is addressing a review-fix follow-up, the commit body
        MUST include a short note on which review feedback was addressed; the
        example above names the reviewer concern it satisfies. Git push must
        still succeed; do not push commentary-only commits with no diff.
      SECTION
    end

    def include_section?(section) # @spec FOCUSED-RUN-003
      return false if technical_acceptance?
      return true if general_or_label_action_focus?
      return true if section.in?(%i[ci_failures code_review]) && paired_pr_repair

      scoped_section_for_focus == section
    end

    def general_or_label_action_focus?
      focus.in?([ "general", "label_action" ])
    end

    def scoped_section_for_focus
      {
        "ci_fix" => :ci_failures,
        "review_feedback" => :code_review,
        "merge_conflict" => :merge_conflicts,
        "conversation" => :conversation,
        "performance_regression" => :page_load_regression,
        "issue_implementation" => :issue_requirements
      }[focus]
    end

    def include_issue_requirements_section?
      include_section?(:issue_requirements) && issue_requirements_present?
    end

    def include_merge_conflicts_section?
      include_section?(:merge_conflicts) && merge_conflicts_present?
    end

    def include_ci_failures_section?
      include_section?(:ci_failures) && ci_failures_present?
    end

    def include_conversation_section?
      include_section?(:conversation) && conversation_comments_present?
    end

    def merge_conflicts_present?
      !rebase_succeeded
    end

    def ci_failures_present?
      failing_checks.any? { |check| check[:conclusion].present? }
    end

    def issue_requirements_present?
      linked_issue?
    end

    def review_threads_present?
      trusted_review_threads.any?
    end

    def review_feedback_present?
      return review_threads_present? unless standalone_review_feedback_context?

      review_threads_present? || trusted_top_level_reviews.any?
    end

    # Standalone review bodies are repair context only for a general run or a
    # focused review-feedback run. Other focused runs still inspect inline
    # threads for their deferred-work summary, without paying for or exposing
    # standalone review content outside its intended context.
    def standalone_review_feedback_context?
      focus.in?([ "general", "review_feedback" ])
    end

    def conversation_comments_present?
      actionable_conversation_comments.any?
    end

    def use_focused_priority_list?
      focused_priority_section_present? || focus == "label_action"
    end

    def focused_priority_section_present?
      {
        "tdd_test_revision" => tdd_test_revision?,
        "ci_fix" => include_ci_failures_section?,
        "review_feedback" => includes_code_review_feedback?,
        "merge_conflict" => include_merge_conflicts_section?,
        "conversation" => include_conversation_section?,
        "performance_regression" => include_page_load_regression_section?,
        "issue_implementation" => include_issue_requirements_section?
      }.fetch(focus, false)
    end

    def focused_priority_list
      "1. #{focused_priority_item}"
    end

    def paired_repair_instruction
      return unless paired_pr_repair

      primary = focus == "ci_fix" ? "CI failure" : "review finding"
      "Before editing, check whether the inline review finding and CI diagnostic have a shared cause. " \
        "If so, make one focused repair and provide separate evidence for the review finding and the CI check. " \
        "Otherwise, address only the primary task (#{primary}) and report the other as outstanding."
    end

    def focused_priority_item
      return "Investigate the CI diagnostic and the inline review finding at the same location" if paired_pr_repair

      # @spec FOCUSED-RUN-022
      if focus == "review_feedback"
        return "Address the unresolved code review comments on this PR. Run a focused regression test before editing " \
          "to check each finding against the current checkout. " \
          "Use an existing test or a temporary test in the isolated checkout. If it reproduces the finding, fix it and rerun the test. " \
          "If it already passes, explain how it exercises the reported behavior and avoid unrelated edits. " \
          "In your final answer report each result on a separate line starting with PAID_REVIEW_TEST: followed by the thread ID, " \
          "test location, behavior checked and observed result. If inconclusive, identify the specific missing evidence and leave the thread open."
      end

      {
        "tdd_test_revision" => "Revise the proposed tests using the rejected test-review feedback",
        "ci_fix" => "Fix the failing CI checks on this PR",
        "merge_conflict" => "Resolve the merge conflicts on this PR",
        "conversation" => "Address the actionable conversation comments on this PR",
        "performance_regression" => "Fix the page load regression this PR introduced",
        "issue_implementation" => "Close implementation gaps against the linked issue for this PR",
        "label_action" => "Handle the actionable labels on this PR"
      }.fetch(focus, "Complete the scoped task for this PR")
    end

    # @spec TDD-PR-007
    def tdd_test_revision?
      focus == "tdd_test_revision" && tdd_review_feedback.present?
    end

    def tdd_review_feedback
      metadata = agent_run&.external_metadata
      return {} unless metadata.is_a?(Hash)

      metadata["tdd_review_feedback"].to_h
    end

    def tdd_test_revision_section
      reviews = Array(tdd_review_feedback["reviews"])
      threads = Array(tdd_review_feedback["threads"])
      review_text = reviews.map { |review| "- **#{review["author"]}** (review ##{review["review_id"]}): #{review["body"]}" }
      thread_text = threads.flat_map do |thread|
        Array(thread["comments"]).map do |comment|
          location = [ comment["path"], comment["line"] ].compact.join(":")
          "- **#{comment["author"]}**#{" (#{location})" if location.present?}: #{comment["body"]}"
        end
      end

      PromptAssembly::Section.new(
        key: :tdd_test_revision,
        source: :tdd_test_review,
        content: <<~SECTION,
          # Rejected Test Review: Revise Tests Only

          The following trusted review evidence caused the current TDD test-review rejection:

          #{(review_text + thread_text).join("\n")}

          Revise the proposed tests to address this feedback. Do not implement
          production behavior in this run. Completion means the updated tests
          are pushed and this PR is returned to the TDD test-review gate for a
          fresh verdict; it does not mean implementation may begin.
        SECTION
        trust_level: :trusted,
        required: true,
        inclusion_reason: "trusted current TDD test-review rejection snapshot"
      )
    end

    def deferred_issue_descriptions
      descriptions = []
      descriptions << "merge conflicts with the base branch" if defer_issue?(:merge_conflicts) && merge_conflicts_present?
      descriptions << "failing CI checks" if defer_issue?(:ci_failures) && ci_failures_present?
      descriptions << "implementation gaps against the linked issue" if defer_issue?(:issue_requirements) && issue_requirements_present?
      descriptions << "unresolved code review comments" if defer_issue?(:code_review) && review_feedback_present?
      descriptions << "actionable conversation comments" if defer_issue?(:conversation) && conversation_comments_present?
      descriptions
    end

    def defer_issue?(section)
      focused? && !include_section?(section)
    end

    # Memoized data fetchers

    def failing_checks
      @failing_checks ||= begin
        checks = github_client.check_runs_for_ref(project.full_name, pr_data.head.sha)
        checks.reject { |c| Ci::FailureContext::GREEN_CONCLUSIONS.include?(c[:conclusion].to_s) }
      rescue GithubClient::Error
        []
      end
    end

    # @spec FOCUSED-RUN-019
    def paired_repair_enabled?
      return @paired_repair_enabled if defined?(@paired_repair_enabled)

      @paired_repair_enabled = agent_run&.automatic? && agent_run.create_pr_goal? &&
        FeatureFlags.enabled?(:paired_pr_repairs, project:)
    end

    def find_paired_pr_repair
      return unless focus.in?(%w[ci_fix review_feedback]) && paired_repair_enabled?
      return unless agent_run.focus == focus && rebase_succeeded && agent_run.expected_remote_head_sha.present?
      return unless agent_run.project_id == project.id && agent_run.source_pull_request_number == pr_number
      return if agent_run.tdd_phase.present?
      return if agent_run.external_metadata.key?(ReviewThreads::FollowupAssessment::RECOVERY_KEY)
      return if agent_run.external_metadata.key?(PullRequests::TechnicalMergeBlockers::FOLLOWUP_METADATA_KEY)

      head = pr_data.head.sha
      return unless head == agent_run.expected_remote_head_sha
      rebase = agent_run.agent_run_phases.where(phase_key: "rebase_branch").order(:id).last
      return unless rebase&.status == "completed" && rebase.metadata["branch_changed"] == false
      thread = paired_review_thread(head)
      return unless thread

      check = paired_ci_check(head)
      return unless check

      comment = thread[:comments].first
      @paired_diagnostic = ci_failure_context.diagnostic_at(path: comment[:path], line: comment[:line])
      return unless @paired_diagnostic

      { head_sha: head, check_id: check[:id], thread_id: thread[:id], path: comment[:path], line: comment[:line] }
    end

    def paired_review_thread(head)
      return unless unresolved_threads.one? && unresolved_threads.first[:comments].one?
      return unless trusted_review_threads.one? && trusted_top_level_reviews.empty?
      return if @top_level_reviews_unavailable || planning_pr?

      thread = trusted_review_threads.first
      comment = thread[:comments].first
      return if thread[:comment_count] && thread[:comment_count] != 1
      return if thread[:original_comment_id] && thread[:original_comment_id] != comment[:id]

      thread if thread[:id].present? && comment[:commit_id] == head && comment[:body].present?
    end

    def planning_pr?
      return @planning_pr if defined?(@planning_pr)

      @planning_pr = AgentRun.planning_run_for_pr(project_id: project.id, pr_number:).present?
    end

    def paired_ci_check(head)
      return unless failing_checks.one?

      check = failing_checks.first
      return unless check[:head_sha] == head && check[:id].present?
      return unless check[:status] == "completed" && check[:conclusion] == "failure"

      check
    end

    def paired_ci_section
      PromptAssembly::Section.new(
        key: :ci_failures, source: :ci_failures, trust_level: :quarantined, required: true,
        content: "# CI check #{paired_pr_repair[:check_id]} at the reviewed location\n\n#{ci_failure_output_section(@paired_diagnostic)}",
        inclusion_reason: "CI diagnostic at the trusted review location"
      )
    end

    def ci_failure_context
      @ci_failure_context ||= Ci::FailureContext.call(
        repo: project.full_name,
        checks: failing_checks,
        github_client: github_client,
        include_workflow: focus != "review_feedback",
        ref: pr_data.head.sha
      )
    end

    def unresolved_threads
      @unresolved_threads ||= begin
        threads = github_client.review_threads(project.full_name, pr_number)
        threads.reject { |t| t[:is_resolved] }
      rescue GithubClient::Error
        []
      end
    end

    def human_review_threads_present?
      unresolved_threads.any? do |thread|
        thread[:comments].any? { |comment| human_review_comment?(comment) }
      end
    end

    # Human context excludes every bot author: Paid's own bot, GitHub App
    # bots (logins ending in "[bot]"), and runner bots posting under bare
    # aliases. Unlisted review bots must not be misread as human, or
    # review-feedback runs would block on bot-authored threads even though
    # their comments are excluded from prompt instructions.
    def human_review_comment?(comment)
      login = comment[:author].to_s.downcase
      login.present? &&
        !project.paid_bot_author?(login) &&
        !RunnerSupport.github_bot_username?(login)
    end

    # Filters unresolved review threads to only include comments authored by
    # allowlisted collaborators or enabled review bots. GitHub's review-thread
    # API can report app authors without "[bot]", so the review-thread path
    # admits the configured bot-login set without broadening comment trust.
    # @spec FOCUSED-RUN-009
    def trusted_review_threads
      @trusted_review_threads ||= unresolved_threads.filter_map do |thread|
        kept_comments = thread[:comments].select do |comment|
          trusted_review_thread_author?(comment[:author])
        end
        next nil if kept_comments.empty?

        thread.merge(comments: kept_comments)
      end
    end

    # Per-comment TrustedInputs for comments authored by non-allowlisted
    # collaborators. These become excluded sections during assembly so
    # they appear as provenance only.
    def excluded_review_thread_inputs
      unresolved_threads.flat_map do |thread|
        thread[:comments].filter_map do |comment|
          next if trusted_review_thread_author?(comment[:author])

          PromptAssembly::TrustedInput.new(
            kind: :review,
            source: :review_thread,
            login: comment[:author],
            body: nil,
            trust: :excluded,
            exclusion_reason: comment[:author].present? ? "author_not_in_allowlist" : "missing_author_identity"
          )
        end
      end
    end

    # Standalone reviews have no resolvable thread identity. Keep excluded
    # authors' provenance body-free, exactly like excluded inline comments.
    def excluded_top_level_review_inputs
      top_level_reviews.filter_map do |review|
        next if trusted_review_thread_author?(review[:user_login])

        PromptAssembly::TrustedInput.new(
          kind: :review,
          source: :pull_request_review,
          login: review[:user_login],
          body: nil,
          trust: :excluded,
          exclusion_reason: review[:user_login].present? ? "author_not_in_allowlist" : "missing_author_identity"
        )
      end
    end

    # A reviewer's latest state is authoritative for that reviewer: a clean
    # review supersedes an older finding. COMMENTED and CHANGES_REQUESTED are
    # the GitHub states that can carry normal repair feedback.
    # @spec PROMPT-ASSEMBLY-026
    def trusted_top_level_reviews
      latest_reviews_by_trusted_author.values
        .select do |review|
          review[:state].in?([ "COMMENTED", "CHANGES_REQUESTED" ]) &&
            review[:body].to_s.strip.present? &&
            !paid_agent_clean_review?(review) &&
            !review_bot_clean_review?(review) &&
            standalone_review_body?(review)
        end
        .sort_by { |review| [ review[:submitted_at] || Time.at(0), review[:id].to_i ] }
        .last(max_prompt_comments)
    end

    def standalone_review_body?(review)
      return true unless review[:state] == "COMMENTED" && RunnerSupport.runner_bot_username?(review[:user_login])

      if review[:id].nil?
        @top_level_reviews_unavailable = true
        return false
      end

      comments = standalone_bot_review_comments
      return false if @top_level_reviews_unavailable

      comments.none? { |comment| comment[:pull_request_review_id].to_s == review[:id].to_s }
    end

    def standalone_bot_review_comments
      @standalone_bot_review_comments ||= begin
        comments = github_client.pull_request_review_comments(project.full_name, pr_number)
        raise GithubClient::Error, "Review comment inventory unavailable" if comments.nil?

        comments
      end
    rescue GithubClient::Error => error
      @top_level_reviews_unavailable = true
      Rails.logger.warn(message: "prompts.pr_review_comment_context_unavailable", project_id: project.id,
        pr_number: pr_number, error_class: error.class.name)
      @standalone_bot_review_comments = []
    end

    # The paid-agent verifier's clean marker records an agent_harness semantic
    # verdict. It is not repair feedback even though GitHub represents the
    # verdict as a COMMENTED review with a nonblank body.
    def paid_agent_clean_review?(review)
      RunnerSupport.runner_bot_username_for?("paid_agent", review[:user_login]) &&
        review[:body].to_s.include?(Github::ReviewMarker::CLEAN_REVIEW_MARKER)
    end

    def review_bot_clean_review?(review)
      RunnerSupport.runner_bot_username?(review[:user_login]) &&
        RunnerSupport::REVIEW_BOT_CLEAN_PATTERN.match?(review[:body].to_s)
    end

    def latest_reviews_by_trusted_author
      top_level_reviews
        .select { |review| trusted_review_thread_author?(review[:user_login]) }
        .group_by { |review| review[:user_login].to_s.downcase }
        .transform_values { |reviews| reviews.max_by { |review| [ review[:submitted_at] || Time.at(0), review[:id].to_i ] } }
    end

    def top_level_reviews
      @top_level_reviews ||= github_client.pull_request_reviews(project.full_name, pr_number)
    rescue GithubClient::Error => error
      @top_level_reviews_unavailable = true
      Rails.logger.warn(message: "prompts.pr_review_context_unavailable", project_id: project.id,
        pr_number: pr_number, error_class: error.class.name)
      @top_level_reviews = []
    end

    def trusted_review_thread_author?(login)
      PromptAssembly::Trust.review_thread_author_trusted?(project, login)
    end

    def trusted_comments
      @trusted_comments ||= begin
        actionable_conversation_comments
      rescue GithubClient::Error
        []
      end
    end

    # Single shared fetch for conversation comments: trusts the comments
    # back to a sufficient limit and captures excluded comments as
    # TrustedInput objects for provenance. Both #trusted_conversation_comments
    # and #excluded_conversation_inputs read from this memoized result so
    # the GitHub fetch happens exactly once per build.
    def classified_conversation_comments_with_backfill
      @classified_conversation_comments_with_backfill ||= begin
        classified = classified_conversation_comments
        pages_fetched = recent_comment_page_window

        while classified[:trusted].size < max_prompt_comments && pages_fetched < MAX_RECENT_COMMENT_PAGES
          break unless classified[:page_state]&.respond_to?(:next_older_page_url) && classified[:page_state].next_older_page_url

          older_page = github_client.fetch_issue_comment_page(classified[:page_state].next_older_page_url)
          classified = merge_classified_page(
            classified,
            fetch_and_classify(older_page)
          )
          pages_fetched += 1
        end

        classified
      rescue GithubClient::Error
        { trusted: [], excluded: [], page_state: nil }
      end
    end

    def trusted_conversation_comments
      classified_conversation_comments_with_backfill[:trusted].last(max_prompt_comments)
    end

    # @spec FOCUSED-RUN-016
    def operator_report_comment_ids
      @operator_report_comment_ids ||= begin
        comments = trusted_conversation_comments
        revision = pr_data&.head&.sha
        pull_request = if issue&.is_pull_request? && issue.github_number == pr_number
          issue
        else
          project.issues.pull_requests_only.find_by(github_number: pr_number)
        end
        if comments.any? && pull_request && revision.present?
          identities = PullRequests::RecordOperatorAcceptanceReport.recorded_identities(pull_request:, revision:)
          comments.filter_map do |comment|
            identity = PullRequests::RecordOperatorAcceptanceReport.identity_for(pull_request:, comment:, revision:)
            comment.id.to_s if identities.include?(identity)
          end.to_set
        else
          Set.new
        end
      end
    end

    def operator_report_comments
      trusted_conversation_comments.select { |comment| operator_report_comment_ids.include?(comment.id.to_s) }
    end

    def actionable_conversation_comments
      trusted_conversation_comments.reject { |comment| operator_report_comment_ids.include?(comment.id.to_s) }
    end

    # Tracks the excluded comments observed during backfill so the
    # assembler can record their provenance without leaking bodies.
    def excluded_conversation_inputs
      classified_conversation_comments_with_backfill[:excluded]
    end

    def classified_conversation_comments
      page = github_client.recent_issue_comments(
        project.full_name,
        pr_number,
        pages: recent_comment_page_window
      )
      fetch_and_classify(page)
    end

    def fetch_and_classify(page)
      classified = { trusted: [], excluded: [], page_state: page }

      Array(page).each do |comment|
        input = PromptAssembly::Trust.classify_comment(project, comment, source: :conversation)
        if input.trusted?
          classified[:trusted] << comment
        else
          classified[:excluded] << input
        end
      end

      classified
    end

    def merge_classified_page(accumulated, new_page)
      {
        trusted: accumulated[:trusted] + new_page[:trusted],
        excluded: accumulated[:excluded] + new_page[:excluded],
        page_state: new_page[:page_state]
      }
    end

    def prompt_comment_settings
      @prompt_comment_settings ||= begin
        settings = AgentRuns::UserSettingsResolver.call(project: project, strict: false)
        {
          max_comments: settings&.max_prompt_comments || DEFAULT_MAX_COMMENTS,
          max_comment_length: settings&.max_comment_length || DEFAULT_MAX_COMMENT_LENGTH
        }
      end
    end

    def max_prompt_comments
      prompt_comment_settings[:max_comments]
    end

    def max_comment_length
      prompt_comment_settings[:max_comment_length]
    end

    def recent_comment_page_window
      [
        [ (max_prompt_comments.to_f / GITHUB_COMMENTS_PER_PAGE).ceil, 1 ].max,
        MAX_RECENT_COMMENT_PAGES
      ].min
    end

    def select_trusted_comments(comments)
      self.class.select_trusted_comments(comments, project: project)
    end

    def truncate_comment_body(body)
      return body if body.length <= max_comment_length

      "#{body[0, max_comment_length]}… [truncated]"
    end

    # Primary detected language, used for DB-aware setup guidance by the
    # ServiceContainerSections concern. Test/lint command resolution is
    # polyglot-aware via LanguageCommands below.
    def detected_language
      @detected_language ||= LanguageCommands.detected_language(project)
    end

    def detected_lint_command
      LanguageCommands.format_for_prompt(LanguageCommands.lint_commands_for(project, db_available: database_available?))
    end

    def detected_test_command
      LanguageCommands.format_for_prompt(LanguageCommands.test_commands_for(project, db_available: database_available?))
    end

    # Whether the agent's runtime environment has a usable database service
    # container. The prompt and the pre-commit hook must agree on this so a
    # PR follow-up run does not contradict itself by running services that
    # weren't actually provisioned (#4305, POLYGLOT-TEST-011).
    def database_available?
      !database_capability.unavailable?
    end

    def database_capability
      @database_capability ||= Prompts::ServiceContainerSections.database_capability(
        project: project,
        agent_run: agent_run
      )
    end
  end
end
