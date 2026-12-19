# frozen_string_literal: true

module Prompts
  # @spec CREATE-FEATURE-001
  # @spec CREATE-FEATURE-002
  # @spec CREATE-FEATURE-003
  # @spec RDR-ROLLOUT-GUARD-003
  # @spec FEATURE-CREATION-008
  # @spec FEATURE-APPROVAL-019
  #
  # Builds the agent prompt for a `create_feature` run. The run is responsible
  # for taking a structured feature brief (collected via chat or the
  # needs-input/clarifying-questions flow), researching the repo, writing an
  # RDR document, updating `docs/rdrs/README.md`, opening a docs-only PR, and
  # decomposing the RDR's Implementation Plan into a tree of linked GitHub
  # issues.
  #
  # The brief is sourced from `agent_run.external_metadata["feature_brief"]`
  # (see RDR-053 §2). The repo is the source of truth for RDR numbering — the
  # agent reads the highest existing `docs/rdrs/RDR-*.md` number and increments.
  # A `target_rdr_number` in the brief, when present, pins the numbering.
  #
  # The composed prompt is sourced from the DB-stored prompt
  # (`coding.create_feature_prompt`) when present, falling back to the
  # in-code `FALLBACK_PROMPT` so the run can execute before seed completion.
  # This mirrors RDR-009's prompt-evolution pattern.
  class BuildForCreateFeature
    PROMPT_SLUG = "coding.create_feature_prompt"

    # Rollout-guard rule interpolated into the prompt as {{flag_guard_rule}}.
    # The Paid wiring is only demanded when repository scan evidence confirms
    # its API; every other project is told to gate behavior with its own
    # mechanism (#4172).
    # @spec RDR-ROLLOUT-GUARD-003
    RAILS_FLAG_GUARD_RULE = "For feature flags, name the implementation issue that adds the key to " \
      "`FeatureFlags::DEFINITIONS` and wires the runtime decision through `FeatureFlags.enabled?(:flag_name, project:)`."
    # @spec RDR-ROLLOUT-GUARD-004
    GENERIC_FLAG_GUARD_RULE = "For feature flags, name where the flag key is defined and how runtime behavior " \
      "reads it, using this repository's own flag or config mechanism; do not port another project's flag system into this repo."

    # Documentation copy of the prompt this class builds. Seeded into the
    # Prompts admin UI for reference; `build` composes the live prompt from
    # project_name/feature_brief/lid_mode and does not render this template.
    FALLBACK_PROMPT = <<~'PROMPT'.freeze
      # Task

      Create a new feature for {{project_name}} ({{full_name}}) by authoring an RDR
      (Recommendation Decision Record) and a tree of implementation issues.

      # Feature brief

      The user has provided the following structured brief for this feature.
      Use it as the seed for the RDR's Problem Statement, Context, and
      Proposed Solution; do not invent facts the brief does not support. When
      the brief includes problem framing, preserve supplied evidence,
      user-confirmed choices, and unresolved assumptions or AI hypotheses as
      distinct categories. A selected framing the brief does not explicitly
      mark user-confirmed (`selected_framing_confirmed: true`) is a proposed
      framing — treat it as a hypothesis, not a settled user choice.

      {{feature_brief}}

      {{lid_section}}

      # Instructions

      1. **Research**: Read the repository. Identify the files, modules, and
         conventions relevant to the brief. Read the existing RDRs under
         `docs/rdrs/` for format and tone, plus `docs/rdrs/README.md` for the
         index layout and section structure. Read `docs/ARCHITECTURE.md`,
         `docs/STYLE_GUIDE.md`, and any other relevant architecture doc.
      2. **Number the RDR**: List `docs/rdrs/RDR-*.md`, find the highest
         existing number, and add one. If the feature brief specifies a
         `target_rdr_number`, use that instead.
      3. **Write the RDR**: Create `docs/rdrs/RDR-0XX-<slug>.md` (slug is a
         short kebab-case summary of the title) following the section
         structure in `docs/rdrs/README.md`:
         - Metadata (date, status: Draft, type, priority, related RDRs/issues)
         - Problem Statement
         - Context
         - Research Findings
         - Proposed Solution (with rationale)
         - Alternatives Considered
         - Trade-offs and Consequences
         - Rollout Guard
         - Implementation Plan (phases/steps)
         - Validation (testing approach and scenarios)
         Apply problem framing where present: use the selected framing
         (labelled user-confirmed or proposed) in Problem Statement;
         observations and supplied evidence/references in
         Context and Research Findings; material framings in Alternatives
         Considered; and desired outcome plus reconsideration conditions in
         Validation. Keep implementation acceptance criteria (for example,
         "notifications are delivered correctly") separate from a desired user
         outcome (for example, "review waiting time decreases"); neither is
         evidence that the outcome has already been achieved.
      4. **Update the index**: Add a row for the new RDR to `docs/rdrs/README.md`
         in the appropriate section, matching the table format already in use.
      5. **Open a docs-only PR**: Open a pull request whose diff contains only
         the new RDR file and the README update. Describe the PR so a reviewer
         can find the feature brief for context. Immediately apply the
         structured review hold through the GitHub API proxy; no `gh` CLI exists
         in this environment. Use the repository and pull request number from
         the PR URL:

         ```bash
         curl -X POST --connect-timeout 10 --max-time 30 \
           "$GITHUB_API_URL/repos/<owner>/<repo>/issues/<pr_number>/labels" \
           -H "Content-Type: application/json" \
           -H "X-Agent-Run-Id: $AGENT_RUN_ID" \
           -H "X-Proxy-Token: $PROXY_TOKEN" \
           --data-binary '{"labels":["paid-hold-review"]}'
         ```

         The PR needs a human decision before it can land. Do not include code
         changes.
      6. **Decompose into an issue tree**: Read the RDR's Implementation Plan
         and produce one epic issue, one issue per phase (or per task, for
         small RDRs), and one final RDR closeout/validation issue. The closeout
         issue must depend on the implementation chain and follow
         `docs/rdrs/closeout-checklist.md`. Each issue body must:
         - Reference the RDR by number (`Part of RDR-0XX`)
         - Keep parent/child and related-work links outside the dependency block.
         - Put actual prerequisites in one `## Dependencies` section bounded by
           `<!-- paid:dependencies:start -->` and `<!-- paid:dependencies:end -->`.
           Use list items `Implementation of #N` for a consumed implementation
           contract, `Acceptance of #N` for a required accepted outcome, or
           `Deployment of #N` for an operating prerequisite. Qualified
           `owner/repo#N` references are supported. Name the required capability
           after an em dash. Never treat a merged draft or partial PR as proof
           of a satisfied milestone. Put discovery history outside the bounds.
         Be parseable by `Issues::ParseDependencies`. File issues via the
         existing cross-repo issue-filing path.
      7. **Emit open decisions**: If the brief or your research left material
         questions or assumptions a human must settle before approving the
         design, emit them in your final output inside an HTML comment block,
         exactly in this shape:

         ```
         <!-- feature-decisions-start -->
         [
           {"kind": "question", "design_claim": "The design claim this affects", "prompt": "The clarifying question"},
           {"kind": "inferred_decision", "design_claim": "The design claim this affects", "prompt": "[inferred] the assumption you made"}
         ]
         <!-- feature-decisions-end -->
         ```

         `kind` is `question` (something you need answered) or
         `inferred_decision` (an assumption you made that a human should
         confirm or reject). `design_claim` names the part of the design the
         decision affects. Emit the block only when at least one genuine open
         decision exists — omit the entire block otherwise, and never invent
         decisions your research did not surface.

      # Rules — you MUST follow these

      - **Research before writing.** Every claim in the RDR's Context and
        Research Findings sections must trace to a real file, symbol, or doc.
        Do not invent components that do not exist.
      - **Honour the brief.** Do not invent facts the brief does not support.
        If the brief is silent on something the RDR requires, mark it as
        `[inferred]` in the RDR, surface it in the PR description for human
        review, and emit it in the `feature-decisions` block (step 7) as an
        `inferred_decision` so it reaches the approval Inbox.
      - **Preserve evidence status.** Do not promote an unresolved assumption
        or AI hypothesis into a confirmed fact, and do not fabricate customer
        evidence. Label supplied evidence, user-confirmed choices, and
        hypotheses distinctly in the RDR. A selected framing the brief does
        not mark user-confirmed is a hypothesis — never present it as a
        user-confirmed choice.
      - **RDR numbering is repo-derived.** Do not hardcode numbers; the repo
        is the source of truth.
      - **Docs-only PR.** The RDR PR must contain only `docs/rdrs/` changes.
        No code, no test, no config edits in the same PR.
      - **Issues reference the RDR.** Every filed issue must link back to the
        RDR by number so the tree is traceable to the specification.
      - **Guard incomplete runtime behavior.** If the RDR changes runtime
         behavior, its `## Rollout Guard` section must name a feature flag or
         config gate, default state, enablement surface, rollback action, and
         cleanup criteria. {{flag_guard_rule}} Use
         `docs-only`, `migration-only`, or `none required` only with a short
         justification. Implementation issues must preserve that guard until the
         RDR closeout audit marks the behavior complete and safe by default.
      - **Lint and tests MUST pass** for any non-RDR changes (none expected in
        this run).

      When you're done, commit and push the RDR PR. Do not merge.
    PROMPT

    def self.call(...)
      new(...).build
    end

    attr_reader :project_name, :full_name, :feature_brief, :lid_mode, :feature_flags_pattern

    # Defaults to false so a project without scan evidence is never told to
    # port a foreign flag system; the AgentRun caller resolves the value via
    # Features::FlagGuardPattern.
    def initialize(project_name:, full_name:, feature_brief:, lid_mode: nil, feature_flags_pattern: false)
      @project_name = project_name
      @full_name = full_name
      @feature_brief = feature_brief.to_h
      @lid_mode = lid_mode
      @feature_flags_pattern = feature_flags_pattern
    end

    def build # @spec DEPENDENCY-DECLARATIONS-016
      rendered = Prompts::Render.call(
        slug: PROMPT_SLUG,
        project: nil,
        variables: variables,
        fallback: -> { fallback_prompt }
      )
      guidance = ProjectConventions::InjectIntoPrompt::DEPENDENCY_GUIDANCE
      return rendered if rendered.rstrip.end_with?(guidance.rstrip)

      "#{rendered.rstrip}\n\n#{guidance}"
    end

    private

    def variables
      {
        project_name: project_name,
        full_name: full_name,
        feature_brief: formatted_brief,
        lid_mode: lid_mode.to_s,
        lid_section: lid_section,
        flag_guard_rule: flag_guard_rule
      }
    end

    # @spec RDR-ROLLOUT-GUARD-003
    # @spec RDR-ROLLOUT-GUARD-004
    def flag_guard_rule
      feature_flags_pattern ? RAILS_FLAG_GUARD_RULE : GENERIC_FLAG_GUARD_RULE
    end

    def formatted_brief
      [
        "Title: #{feature_brief['title']}",
        "",
        "Problem: #{feature_brief['problem']}",
        "",
        "Desired behavior: #{feature_brief['desired_behavior']}",
        "",
        brief_section("Constraints", feature_brief["constraints"]),
        brief_section("Rejected alternatives", feature_brief["rejected_alternatives"]),
        scope_section,
        problem_framing_section,
        "",
        "Done criteria: #{feature_brief['done_criteria']}",
        "",
        "LID requested: #{feature_brief['lid_requested']}",
        "Target RDR number: #{feature_brief['target_rdr_number'] || '(derive from repo)'}"
      ].compact.reject(&:empty?).join("\n")
    end

    def brief_section(label, items)
      return nil if Array(items).blank?

      "#{label}:\n" + Array(items).map { |item| "- #{item}" }.join("\n")
    end

    def scope_section
      scope = feature_brief["scope"]
      return nil unless scope.is_a?(Hash)

      parts = []
      parts << brief_section("Scope (in)", scope["in"])
      parts << brief_section("Scope (out)", scope["out"])
      parts.compact.join("\n\n")
    end

    def problem_framing_section
      framing = feature_brief["problem_framing"]
      return unless framing.is_a?(Hash)

      sections = [
        brief_section("Observations", framing["observations"]),
        brief_section("Supplied evidence/references", framing["evidence_references"]),
        brief_section("Affected stakeholders", framing["affected_stakeholders"]),
        selected_framing_section(framing),
        text_section("Selected-framing rationale", framing["selected_framing_rationale"]),
        brief_section("Material alternative framings", framing["alternative_framings"]),
        brief_section("Unresolved assumptions / AI hypotheses", framing["unresolved_assumptions"]),
        text_section("Desired user outcome (not yet achieved)", framing["desired_outcome"]),
        brief_section("Conditions to reconsider", framing["reconsideration_conditions"])
      ].compact
      return if sections.empty?

      "Problem framing:\n" + sections.join("\n\n")
    end

    # @spec FEATURE-CREATION-008 — the confirmation flag is caller-supplied
    # metadata: the direct tool path stores any JSON brief verbatim, so a
    # framing earns the user-confirmed label only when the brief explicitly
    # asserts it. Anything else renders as a hypothesis, never a settled
    # user choice.
    def selected_framing_section(framing)
      value = framing["selected_framing"]
      return if value.blank?

      if framing["selected_framing_confirmed"] == true
        text_section("User-confirmed selected framing", value)
      else
        text_section("Proposed selected framing (not user-confirmed — treat as a hypothesis)", value)
      end
    end

    def text_section(label, value)
      return if value.blank?

      "#{label}: #{value}"
    end

    def lid_section
      return lid_enabled_section if lid_mode.present?
      return lid_requested_section if feature_brief["lid_requested"]

      ""
    end

    def lid_enabled_section
      <<~LID.strip
        # LID Integration

        This project uses Linked-Intent Development (LID) in `#{lid_mode}` mode.
        After this run completes, a `lid_planning` run will convert this RDR into
        LID artifacts (HLD/LLD/EARS) using the conversion table in RDR-051:
        - Problem Statement → HLD `## Problem`
        - Proposed Solution → LLD `## Approach` / `## System Design`
        - Alternatives Considered → LLD Decisions & Alternatives
        - Validation / acceptance criteria → EARS specs
        - Implementation Plan → cascade ordering

        For the issue tree you file:
        - Each issue body MUST reference relevant EARS spec IDs with `@spec`
          annotations (e.g., `@spec FEAT-NAME-001`) so implementation runs are
          LID-aware from the start
      LID
    end

    def lid_requested_section
      <<~LID.strip
        # LID Bootstrap

        The user has requested LID for this feature but the project is not yet
        LID-enabled. A `lid_planning` adoption run is needed to bootstrap the
        design tree before this feature's RDR can be tracked as intent.

        Include a note in the RDR PR description recommending LID bootstrap
        before implementation begins. Defer Step 6 (issue-tree decomposition)
        until LID adoption is confirmed — file only the RDR docs-only PR in
        this run.
      LID
    end

    # When the DB prompt is missing, render the in-code fallback with the same
    # variable substitutions as the DB template would receive.
    def fallback_prompt
      Prompts::Render.interpolate(FALLBACK_PROMPT, variables)
    end
  end
end
