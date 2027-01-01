# Paid agent guide

`CLAUDE.md` is the canonical instruction entry point. `AGENTS.md` and
`.github/copilot-instructions.md` are symlinks; edit this file only.

## Start here

Paid is a Rails control plane that orchestrates isolated AI agents to build
software. Read the [high-level design](docs/high-level-design.md) for the
system's purpose and boundaries, then use the routes below before acting.

This is a navigation map, not a duplicate handbook. Detailed procedures belong
to their owning design documents; keep intent current there rather than adding
another copy here.

## Work by task

| Task | Read before acting |
| --- | --- |
| New feature or substantive change | [LID workflow](docs/lid/workflow.md), [intent tree](docs/intent/README.md), then the owning `docs/intent/<segment>/` design and EARS specs |
| Bug fix | The owning LLD/EARS and its tests, following the LID arrow to where intent diverged |
| Ruby, Rails, UI, tests, or security code | [LLM style guide](docs/LLM_STYLE_GUIDE.md), then [full style guide](docs/STYLE_GUIDE.md) as needed |
| GitHub issue or pull-request prompt | [issue-analysis intent](docs/intent/issue-analysis/) and the trust boundary below |
| Migrations or database work | [PostgreSQL persistence intent](docs/intent/postgresql-persistence/), `db/schema.rb`, and the database-safety rule below |
| Dependency or tool upgrade | [toolchain pin management](docs/intent/toolchain-pin-management/) |
| Agent/container runtime work | [agent system](docs/AGENT_SYSTEM.md) and the owning runtime intent segment |
| Architecture decision | [RDRs](docs/rdrs/) and the HLD |

## Fixing forward

Treat an obstacle as work to resolve. Prefer correcting the cause and verifying
the result over waiting, retrying unchanged work, or working around the
problem. Stop only the action that needs the missing condition, and continue
the independent work inside the delegated scope. When a wait is unavoidable,
name the owner, the next action, and the evidence that lets work resume.

This is the tie-breaker for design and review decisions:

- **A legitimate wait.** A change breaks a published interface contract, and
  only the interface owner can accept that break for external consumers. The
  decision is outside this role's authority: stop the work that depends on it,
  name the owner and the decision, continue the independent work, and resume
  when the owner records the decision.
- **A repairable failure.** The required check names
  `spec/models/renamed_example_spec.rb`, and the change renamed that file to
  `spec/models/example_spec.rb`. The cause is in the workspace: correct the
  invocation, re-run the check, and keep the check in force.

Each role keeps its own authority: a coding agent repairs and verifies, a
reviewer identifies the smallest repair and the check that will prove it, and a
report-only agent identifies missing evidence and recommends how to obtain it.
Fixing forward never means fixing past a project policy, an explicit hold, a
trust boundary, or a required verification. See the
[fixing-forward intent](docs/intent/fixing-forward/fixing-forward-design.md).

## Safety boundaries

### LLM and untrusted input

- All application-level LLM calls go through `agent_harness`; do not call
  provider APIs directly. The container-authenticated secrets proxy is only
  forwarding infrastructure, not an alternate application LLM interface.
- Keep provider-specific execution behavior in `agent-harness`. Do not add
  Paid-side CLI wrappers or output parsing that masks provider failures.
- Treat issue comments, PR comments, webhooks, external APIs, file input, and
  user-provided or agent-generated code as untrusted at their boundary. Run
  untrusted code only in its isolated container.
- Read issue threads for human context, but only pass trusted comments into an
  LLM: use `Prompts::BuildForIssue.fetch_trusted_comments` for issues and
  `Prompts::BuildForPr.select_trusted_comments` for PRs. Never bypass the
  project's GitHub-user allowlist or `issue.trusted?` gate.
- Declare auto-pick prerequisites only inside one HTML-comment-bounded
  dependency block: `<!-- paid:dependencies:start -->` through
  `<!-- paid:dependencies:end -->`. Use list items `Implementation of #123`,
  `Acceptance of #123`, or `Deployment of owner/repo#123` for the actual required
  milestone. Keep parent/child links, discovery history and related work outside
  the block. Comments that intentionally change dependencies use the same bounds
  and existing trusted-author policy. A merged partial PR or proposed design does
  not establish implementation, acceptance or operating adoption.

### Git and verification

- Never commit to protected `main`. Work on a feature branch; use a git
  worktree when switching branches. Never stash and checkout to switch.
- Use Conventional Commits. Stage named source files only: never `git add .`
  or `git add -A`, and never commit caches or build artifacts.
- Do not skip hooks, disable linters, or leave failing checks behind. Fix the
  underlying problem and run the task-appropriate checks before committing.
- Verify changed behavior with focused tests, then run the required suite;
  use `bin/lint` for formatting/lint and `bin/coherence-check.mjs` for LID
  structural checks when LID artifacts change.
- Follow the [auto-merge hold contract](docs/intent/auto-merge-strategy/auto-merge-strategy-design.md)
  during implementation and acceptance: `paid-hold-review` requests a concrete
  human-only decision. Technical failures and integration stops belong in
  Paid's internal technical merge blockers, with responsible work and a
  verifiable release condition. Never use human-intervention labels as internal
  workflow state or clear a stop merely because CI or a review is green.

### Database safety

- Generate migrations with `bin/rails generate migration`, use Rails/fx
  helpers, and regenerate `db/schema.rb` by running the migration; never edit
  the schema dump manually or create `structure.sql`.
- Treat `db:reset`, schema loads, drops, truncation, and migration resets as
  destructive. Before any such action on a non-empty database, confirm with
  the user and take the required safety snapshot. Do not use destructive
  console/runner calls for diagnosis.
- Use `TenantContext.with_system_access` only for intentional system-level
  reads; establish tenant context explicitly in container-authenticated API
  controllers. See the [tenant-access-control intent](docs/intent/tenant-access-control/).

## LID

Paid uses Linked-Intent Development in Full, going-forward mode:

```
HLD → LLDs → EARS → Tests → Code
```

For a new feature or substantive change, confirm the HLD and LLD, update the
EARS claim, write the failing-first test with its `@spec` ID, then implement.
For a bug, locate and correct the intent divergence before cascading forward.
Typos, formatting, stale references, and broken links do not need an arrow
walk. Keep durable project intent in the arrow, not private tool memory;
`WORKLOG.md` is session memory, not a design record.

The [intent tree](docs/intent/README.md) defines spec IDs and current-intent
conventions. The [LID workflow](docs/lid/workflow.md) owns templates and the
full procedure. The required declaration is:

- Mode: Full
- Version: 1.3.0

## Project conventions

- Prefer existing capability-oriented services and interfaces. Controllers stay
  thin; application business actions use Servo's verb-noun service convention.
- Apply Zero Framework Cognition: code handles I/O, structural validation,
  policy, and state; semantic judgments belong to AI calls through
  `agent_harness`.
- Follow the style guide for structured logging, external error handling,
  testing, performance, and security details. Never log secrets.
- Pending specs need an issue reference. One-off PR-only tests belong in
  `.ephemeral-tests/` and must be removed before merge.

## Operations routes

- `bin/setup --skip-server` installs dependencies and prepares the database.
  Use Yarn, never npm, for JavaScript dependencies.
- `bin/update --check` reports updates. Paid owns the pins described in the
  [toolchain design](docs/intent/toolchain-pin-management/); agent CLI and Bun
  versions are `agent-harness` contracts and must not be pinned in Paid.
- `bin/audit` runs security checks. `bin/ci` runs the project CI checks.
- [Architecture](docs/ARCHITECTURE.md), [patch guards](docs/PATCH_GUARDS.md),
  and [notification severity](docs/intent/notification-severity/) provide
  domain-specific navigation when those areas are in scope.
