# frozen_string_literal: true

# The non-negotiable safety rules that every create_pr prompt must carry.
# This is a required section so the assembler always includes it and never
# suppresses it — even if the DB-stored template is modified to drop them.
#
# @spec PROMPT-ASSEMBLY-015
# @spec POLYGLOT-TEST-011
class PromptAssembly::Sections::SafetyRules
  include PromptAssembly::Sections::Base

  # @spec QUALITY-LOOPS-013
  LOCAL_VERIFICATION_RULES = <<~RULES.strip.freeze
    - **Never run the full test suite inside an agent run**, including through a wrapper or hook. Full-suite execution belongs in CI.
    - Run focused tests for the changed behavior. Use repository-supported local test impact analysis when available, but only if it selects a proper subset. Never fall back to the full suite when selection is unavailable or broad; choose explicit affected tests and report the limitation.
    - Language test commands in this prompt identify runners: add explicit test files, packages, targets or filters before running them. Never execute an unscoped runner or a full-suite CI script.
    - Inspect installed hooks instead of assuming they run tests. Paid-installed hooks can enforce lint, configured mutation checks and TDD write guards; they do not automatically run the test suite. Run focused tests explicitly. If a repository-owned hook requires the full suite, report the conflict as a blocker; do not execute or bypass that hook.
    - Record the exact validation commands, results and missing capabilities. A successful commit or skipped check is not evidence that tests passed.
  RULES

  # @spec PROMPT-ASSEMBLY-033
  GITHUB_ACCESS_RULES = <<~'RULES'.strip.freeze
    # GitHub Access

    Use Paid's authenticated GitHub API proxy for repository metadata, checks,
    comments and labels. Do not assume `gh` is installed. Substitute the
    repository and PR number from your task in this bounded read:

    ```bash
    curl --fail-with-body --connect-timeout 10 --max-time 30 \
      "$GITHUB_API_URL/repos/<owner>/<repo>/pulls/<number>" \
      -H "X-Agent-Run-Id: $AGENT_RUN_ID" \
      -H "X-Proxy-Token: $PROXY_TOKEN"
    ```

    Both authentication headers are required on every proxy request, including
    reads. Use the same headers for authorized writes; the task and proxy policy
    still determine which operations are permitted. Git fetch and commit use
    the configured Git integration; Paid publishes your committed changes.

    Do not print credentials or inspect credential-helper scripts to discover
    authentication. If a required operation is denied or unavailable, report
    the blocked operation and error in your final response. Do not describe
    a permission refusal as human feedback or claim the task is complete.
  RULES

  SAFETY_RULES = <<~RULES.strip
    # Rules — you MUST follow these

    #{LOCAL_VERIFICATION_RULES}

    #{GITHUB_ACCESS_RULES}

    - **Lint and tests MUST pass before every commit.** Do not commit code that fails lint or tests.
    - **Never use `--no-verify`** or any flag that skips git hooks.
    - **Never disable linters** (e.g. rubocop:disable, eslint-disable, noqa) to silence failures. Fix the code instead.
    - **Fix forward** — if a check fails, fix the underlying issue. Do not bypass the check.
    - Work within the existing codebase style and conventions
    - Do not modify unrelated files
    - Focus on completing the specific task in the issue

    When you're done, commit all your changes. Do not push.
  RULES

  TEST_WRITING_SAFETY_RULES = <<~RULES.strip
    # Rules — you MUST follow these

    #{LOCAL_VERIFICATION_RULES}

    #{GITHUB_ACCESS_RULES}

    - **Lint MUST pass before every commit.** Do not bypass hooks or disable linters.
    - In this test-writing run, expected assertion failures that demonstrate missing behavior are permitted. Resolve or clearly report infrastructure, syntax, and unrelated failures; do not treat them as red-phase evidence.
    - **Never use `--no-verify`** or any flag that skips git hooks.
    - **Fix forward** — if a check fails, fix the underlying issue or report the blocker. Do not bypass the check.
    - Work within the existing codebase style and conventions
    - Do not modify unrelated files
    - Focus on completing the specific task in the issue

    When you're done, commit the permitted tests and LID docs only. Do not push.
  RULES

  # Variant emitted when no database service container is provisioned for
  # this run. The container quality hooks will skip the database-dependent
  # test (and mutation) commands, so the standard "tests MUST pass" rule
  # would demand an unavailable suite pass. This variant keeps the lint
  # requirement, requires the runnable subset of tests to actually pass,
  # and explicitly requires the agent to report the skipped
  # database-dependent verification rather than silently passing or
  # provisioning the missing services itself (#4305, POLYGLOT-TEST-011).
  NO_DATABASE_SAFETY_RULES = <<~RULES.strip
    # Rules — you MUST follow these

    #{LOCAL_VERIFICATION_RULES}

    #{GITHUB_ACCESS_RULES}

    - **Lint MUST pass before every commit.** Do not bypass hooks or disable linters.
    - **Runnable tests MUST pass before every commit.** Run only focused tests you can execute in this environment, and fix every real failure in those. Do NOT mark skipped or infrastructure-blocked suites as passing.
    - **Report skipped database-dependent tests.** If the project's test command or pre-commit hook skips a database-dependent suite because no database is available in this environment, list that suite in your final answer and explain that verification was skipped, not passed.
    - **Do NOT provision or install missing services.** Do NOT attempt to install PostgreSQL, Redis, or any other infrastructure service to make an unavailable test suite run.
    - **Never use `--no-verify`** or any flag that skips git hooks.
    - **Never disable linters** (e.g. rubocop:disable, eslint-disable, noqa) or skip flags in test commands to silence failures. Fix the code instead.
    - **Fix forward** — if a check fails, fix the underlying issue. Do not bypass the check.
    - Work within the existing codebase style and conventions
    - Do not modify unrelated files
    - Focus on completing the specific task in the issue

    When you're done, commit all your changes. Do not push.
  RULES

  LEGACY_RULES_SUFFIX = /
    \n{2,}
    (?:When\ you're\ done,\ commit\ all\ your\ changes\.\ Do\ not\ push\.\n{2,})?
    \#\ Rules\ —\ you\ MUST\ follow\ these
    \n{2,}
    (?:- .*(?:\n|$))+
    \s*
    \z
  /x.freeze

  def self.normalize_task_template(text) # @spec QUALITY-LOOPS-013
    template = text.to_s
      .gsub("Run the test suite and fix any failures:", "Run only affected tests using a scoped form of this runner:")
      .gsub("Git pre-commit hooks will automatically run lint and tests when you commit.",
        "Inspect the installed git hooks; do not assume they run tests. Run focused tests explicitly.")
    strip_legacy_suffix(template)
  end

  def self.strip_legacy_suffix(text)
    text.to_s.sub(LEGACY_RULES_SUFFIX, "").rstrip
  end

  private

  def build_section
    # The TDD test-writing phase has its own rules ("expected assertion
    # failures are permitted") that the no-database variant doesn't
    # capture; check it first so a no-database test-writing run still gets
    # the test-writing semantics. The no-database variant applies to
    # ordinary create_pr runs where the agent is expected to land code
    # and verify it.
    return TEST_WRITING_SAFETY_RULES if agent_run&.tdd_test_writing_phase?
    return NO_DATABASE_SAFETY_RULES if database_unavailable?

    SAFETY_RULES
  end

  def required
    true
  end

  def inclusion_reason
    if database_unavailable?
      "non-negotiable safety rules (no-database variant — runner has no database service available)"
    else
      "non-negotiable safety rules"
    end
  end

  # Whether the agent's runtime environment has a usable database service
  # container. When no database is available, the safety rules must NOT
  # demand a database-dependent suite pass — the pre-commit hook already
  # no-op'd that command and the prompt's instruction step would otherwise
  # tell the agent contradictory things (#4305, POLYGLOT-TEST-011).
  def database_unavailable?
    Prompts::ServiceContainerSections.database_capability(
      project: project,
      agent_run: agent_run
    ).unavailable?
  end
end
