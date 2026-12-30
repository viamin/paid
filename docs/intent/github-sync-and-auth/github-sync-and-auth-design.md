---
parent: PAID
prefix: GITHUB-SYNC
---

# Low-Level Design: GitHub Sync and Auth

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment backfills the shipped GitHub polling, cache, and credential posture
> that grew out of RDR-012 and RDR-030.

## Purpose

Paid's GitHub integration now spans two responsibilities that must stay
coherent:

- repository polling and local issue/PR state refresh for automation
- repository credentials and bot identity for reads, writes, and webhooks

This segment records the current brownfield contract after the App rollout. The
original PAT-only assumptions in RDR-012 were superseded by RDR-030, but PAT
fallback remains a supported path for projects that cannot use the App.

## Shipped behavior

The current implementation is polling-first. Each active project runs a durable
GitHub poll workflow that repeatedly fetches issues, reconciles local state,
and drives downstream automation. Webhooks complement that loop by invalidating
cache entries and updating App-installation lifecycle state, but the product
does not depend on webhooks as the sole source of truth for issue discovery.

Issue and PR state is cached locally at multiple layers:

- issues are synchronized into Paid's `issues` table during polling
- poll progress advances by `last_issue_sync_at` watermarks for incremental sync
- request-time API objects such as issues, pull requests, and repo metadata use
  cache invalidation keyed by GitHub webhook event type

Incremental issue-list closure does not establish that a pull request merged.
When staged-closeout adoption is configured, sync resolves the PR detail before recording the closure, retains an
authoritatively observed merge revision for downstream reconciliation, and
does not advance its watermark when that detail is unavailable.

Historical closed PR prerequisites are reconciled independently of the incremental
issue watermark and staged-closeout enrollment. Each project sync selects at
most 50 unresolved closed PR targets of open, same-account dependencies, oldest
observation first, with a one-hour retry interval. It stops between requests
after ten seconds to leave room for the rest of the poll activity. Local edges
retain their project binding. Qualified external edges must match the tracked
project's canonical repository; an upstream-targeting project cannot resolve a
qualified fork reference through an upstream PR with the same number. No
repository-history scan is needed. The target project's client supplies a typed PR response whose number, base repository, URL, closed
state, merge flag, merge timestamp and revision must agree before merge metadata
is recorded. Upstream targets use the configured upstream repository and existing
read credential path; conflicting stored URLs remain blocked.

Rate limits propagate through the activity retry contract. Other provider errors
and identity conflicts are logged with project/target identifiers and leave the
prerequisite blocking. A persisted observation timestamp bounds retries and
rotates the selected page without moving the issue-list watermark. Verified
merges use the existing merge observer and refresh dependent projections; normal
partial-closeout sweeps retain audit deduplication, owner and attempt limits.

Code-scanning alerts are represented as synthetic issues, but their remediation
context is not reduced to a rule title. Sync selects instances matching the
project's target branch explicitly. It retains the alert identity, rule/tool,
message, location range, ref, analyzed commit, category, and analysis key. If
there are no target-branch instances or more than one configuration supplies a
candidate, that ambiguity is rendered as insufficient context rather than
silently using an arbitrary most-recent instance. Scanner timestamps are scan
identity when supplied by GitHub; alert update timestamps are never presented
as scan freshness. The rendered issue carries bounded, untrusted evidence and
prior run/PR outcomes into the final agent prompt. Agents must compare a
historical location to their checkout, investigate false-positive status, and
must not claim scanner resolution without supporting verification.

Dependabot alerts use a separate alert-level coverage ledger rather than the
retired synthetic-issue remediation loop. Each open alert is reconciled by its
repository alert number and dependency/advisory identity, retaining
authoritative advisory evidence and only remediation PRs explicitly supplied
by GitHub. An absent PR is never inferred to be a provider failure: it remains
`unknown` unless GitHub supplies a verified reason. New uncovered alerts have a
seven-day grace period before a blocking operator escalation. An unfixable
alert can be accepted only with an owner, reason, and expiry; deleting the
owner ends the acceptance and returns the alert to the uncovered escalation
path with a fresh grace window. Permission and
ingestion failures are themselves blocking coverage failures.

Dependabot repository configuration is distinct from credential access. When
GitHub explicitly reports that Dependabot alerts are disabled, the coverage
warning identifies that repository setting and offers a project-authorized
operator an explicit enable action. Selecting Dependabot scanning never enables
the GitHub feature. The action uses the project client, including its existing
App-to-active-PAT fallback, to enable vulnerability alerts and thereby the
dependency graph. Automatic security-update pull requests remain a separate
GitHub choice. Paid records the authorized actor and repository, then verifies
both the enabled setting and an alert-list discovery before resolving the
coverage warning; a successful enable followed by unavailable read access
remains a visible permission warning.

## Code-scanning coverage

Code-scanning discovery has a default 24-hour cadence (configurable per
project) and a 24-hour discovery-latency target after a healthy project is
activated. A completed response, including a valid empty alert list, is the
only event that advances the successful-scan watermark. Each fetch separately
records its attempt time, its durable failure kind/reason, and the earliest
retry time. This prevents a 404 or another unavailable response from looking
like a clean snapshot.

Failures use bounded, failure-specific retries: permission and unavailable
configuration failures retry in one hour; rate limits retry at GitHub's reset
time (or in five minutes if it is absent); transient API failures retry in five
minutes. Before import completes, and whenever an operator enables or refreshes
the code-scanning option, Paid probes the alerts endpoint using that project's
resolved App-installation token or PAT. GitHub's explicit response that code
scanning is unsupported, unavailable, or not enabled removes only the
`code_scanning` selection, preserves every other security-alert selection and
all prior findings/remediation evidence, and displays the sanitized reason
beside the setting. A refresh may restore that selection after GitHub setup.
Permission denials, rate limits, transient failures, and ambiguous responses
are not evidence of unavailability and must leave the selection unchanged.
The same rule applies if availability changes after activation; stale
permission notifications are resolved when the explicit unavailable result
disables the selection. Disabled activation and a project that has not enabled the
`code_scanning` alert type are coverage states, not empty findings. Operators
see those states, unavailable failures, and stale/never-completed coverage on
the project health surface.

Verification of an awaiting remediation does not wait for the general
discovery cadence: while an attempt awaits verification, the next successful
coverage check is eligible after one hour. Failure backoff always takes
precedence over that verification cadence.

Resolution reconciliation is narrower than ordinary issue polling. It consumes
only a complete, repository- and target-branch-scoped snapshot covering all
scanner configurations and explicit upstream states. An alert omitted from a
response is unknown, not fixed. Fixed and dismissed dispositions, their reason,
and bounded GitHub evidence remain visible on the synthetic issue; neither
disposition claims that Paid verified a code fix. A later open observation
preserves the remediation-attempt history so operators can distinguish a real
recurrence from a finding that was never scanner-verified.

Remediation has a separate execution gate: immediately before dispatch, Paid
re-reads the alert and accepts only an open alert with its selected default
branch, analyzed commit, scanner configuration, and exactly one usable finding
location. The location requires either the GitHub excerpt read at that commit
or a verified alternate source-read path at that same commit. Any unreadable,
missing, stale, or ambiguous evidence parks the synthetic issue in manual
review with the diagnostic; it never becomes a guessed remediation. The
parking is durable: run failure finalization keeps the manual-review state and
diagnostic instead of degrading to the generic failed state, which would clear
the diagnostic and re-arm auto-pick for a run that evidence validation just
blocked. A resolved or dismissed alert is closed distinctly. The refreshed
issue prompt replaces a stale custom remediation prompt, while preserving its
custom text only as supplementary instructions.

When sync observes a non-PR issue transition from closed back to open, it
resets Paid's internal state to `new`. This makes GitHub's reopened state the
authoritative renewal signal and prevents a prior completion or recommendation
from masking work that is open again.

Signed `issues` webhooks are the authoritative attribution point for externally
initiated issue lifecycle mutations. When GitHub reports that an issue was
reopened or edited, Paid evaluates the webhook sender against the project's
explicit, case-insensitive human GitHub allowlist. The project's implicit Paid
App bot identity is deliberately excluded from human mutation authority, but a
sender matching that identity is recognized as an autonomous Paid write and
preserved. Chat issue edits require a credential authenticated as an allowlisted
human before they write, so a chat user cannot use the Paid App bot identity to
bypass the allowlist. A sender that is neither allowlisted nor the project's App
bot causes Paid to close the issue through the project credential, post a fixed
explanation with an appeal path, and record an audit event containing the
sender, trust result, Paid-origin flag, action, and decision. This keeps an
untrusted reopen or body edit from becoming an automation back door while
allowing authorized Paid writes to complete without re-closing themselves.

Needs-input is a human-answer gate represented by a GitHub label, persisted
clarification questions, and local `paid_state`. Polling reconciles every open
issue or pull request that still has both the label and questions if another
writer has changed its state, restoring `needs_input` unless a paused
clarification run still owns the wait. This also repairs rows that incremental
GitHub polling did not return. Removing the label remains the inverse human
signal that reopens the item for automation. A questionless needs-input item is
repaired by clearing its invalid labels and leaving the wait state, so it cannot
remain invisible in the Inbox and ineligible for automation.

Paid-owned status labels are not operator commands. When a trusted operator
manually applies a needs-input label to an item without persisted clarifying
questions, sync removes the orphaned label, leaves local state intact, and
posts the supported paths: answer Inbox questions, re-trigger automation, or
use `paid-paused` to pause automation. The last label adder is verified through
GitHub label events so Paid writes and untrusted additions remain untouched.

Repository credentials resolve per project. App-backed projects mint
installation tokens and present the App bot identity; PAT-backed projects keep
using their active token. Callers consume an opaque GitHub credential so the
read/write path does not branch on auth mode.

The runtime `GithubClient` surface intentionally separates two kinds of
operations. Methods that add Paid-specific behavior stay explicit on the class
(pagination control, payload shaping, compare summaries, GraphQL helpers,
health-state recording). The plain Octokit pass-throughs stay on a delegated
wrapper that applies the same error translation contract, so callers keep a
small, stable API without duplicating rescue boilerplate throughout the class.

Actions job-log retrieval is a two-hop read. The project-scoped GitHub client
authenticates the GitHub API hop and preserves its normal App/PAT fallback and
error attribution. A successful response may supply one signed Azure Blob
location. Paid validates that location as HTTPS on the approved Azure Blob
host boundary, then downloads it with no `Authorization` header, no further
redirects, and bounded timeout and response size. Unsupported targets, expired
or failed downloads, and oversized content remain unavailable through the CI
diagnostic path; diagnostics contain only derived status/error information and
never signed query strings or credentials.

The API hop respects secondary-limit `Retry-After` seconds and the primary reset
deadline when the response reports zero remaining quota, waiting until both
deadlines permit requests. A secondary response with remaining primary quota
does not inherit that unrelated quota window's reset. Missing or malformed
deadlines use the existing health-state one-minute cooldown instead of epoch
zero. These deadlines follow [GitHub's rate-limit guidance](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api#exceeding-the-rate-limit).

Project-scoped GitHub diagnostics are exposed as a sanitized read model for
customer users and chat agents. The diagnostics report derived facts only:
credential mode, installation/token health, whether the project webhook secret
is configured, whether PAT push fallback is configured and still active, recent
permission-rejection reason codes/messages, and the next recommended operator
or project-owner action for common blockers such as missing `workflows`
permission or a missing webhook secret. The surface intentionally excludes raw
tokens, webhook secrets, installation tokens, request payloads, stack traces,
and host-level logs.

GitHub App installation binding is intentionally conservative. The browser
callback proves user intent only after state verification or an operator-owned
self-hosted setup path. The actual install-to-account association is finalized
only when there is a server-trusted signal such as a `PendingInstallClaim`, an
existing installation row, or a confident account match. Signed installation
webhooks persist lifecycle changes and repository grants, then consume the
claim once the local `GithubInstallation` row becomes authoritative.

Self-hosted deployments configure their own App through the operator-only
manifest flow under `/admin/github_app/setup`. That flow exchanges GitHub's
one-time setup code, persists credentials when possible, and otherwise surfaces
the one-time secret material for manual completion.

Browser redirects in the App install/setup flows are hard-pinned to
`https://github.com` and the expected GitHub App paths. If an internal URL
builder ever produces any other destination, the controller fails closed rather
than emitting the redirect.

## Completed-open issue repair

`repair_completed_open_issues` guards against reading a `create_pr` run's
terminal `completed` status as proof the source issue's acceptance criteria
are met. Each sync re-checks open issues carrying a stale completed or
recommend-close state whose source `create_pr` run recorded a pull request. A
GitHub closing reference on that source PR remains distinct closure evidence.
Without one, the PR's lifecycle determines the next action rather than a
completion verdict. An open or draft PR whose producing run recorded its exact
repository-qualified URL and a gap-free `awaiting_final_audit`
assessment enters `analyzed` while the PR review and merge pipeline runs.
This assessment must have only satisfied or unknown criteria, with at least one
unknown criterion pending audit and an intent revision matching the current
source issue. Changes to closeout evidence remain for the post-merge audit to
reassess. The source issue has no separate human action
and must not enter the Inbox merely because Paid deliberately published
`Tracks`, but `analyzed` remains dependency-blocking until final acceptance is
established. Other open or draft non-closing PRs are parked in `manual_review`
with their linked PR and review-or-merge action. A merged non-closing PR enters
the evidence-backed partial-closeout lane (`paid_state: "analyzed"`).
That state remains blocking to dependencies and is eligible for the bounded,
report-only acceptance-audit sweep; it is not a recommendation to close.

The same repair releases a prior sync-created `manual_review` hold to the
dependency-blocking `analyzed` lane when the recorded audit-pending decision is
now available. It does not clear a hold
with a different producer or reason. If the source issue's intent changed after
the recorded assessment, the Inbox reason names that change and asks for
review against the current requirements. Changes to technical or closeout
evidence remain in the automatic post-merge audit path.

Before changing either state, the repair removes a stale recommend-close label
when it is present. A failed label write leaves the existing state intact, and
the normal GitHub upsert continues to treat an operator's explicit label
removal as a reset to new work. This makes repeated sync idempotent, respects
project label integration, and does not overwrite that operator signal.

A partial implementation still blocked by an unresolved dependency — an open
local blocking issue, a deployment-pending dependency, or an unresolved
external dependency, the same blocking rule `Issue#ready_to_work?` already
applies to Auto-Pick eligibility — is never recommended for closure. The
review hold or evidence-backed closeout state remains blocking to downstream
dependency and subissue checks; neither state makes remaining work satisfied.
The acceptance-audit admission path retains the dependency guard and exposes
the prerequisite rather than starting implementation or closing the issue.

A partial implementation with no outstanding dependency is not recommended
for closure from source-PR bookkeeping. A merged PR instead awaits the
current final acceptance audit; an open or draft PR remains visibly on its
review/merge path. The repair reuses the sync's already-resolved `GithubClient`
rather than opening a second credential for the cycle.

## Projects V2 abandonment

RDR-012 originally included a GitHub Projects V2 branch. As of the 2026-07-09
RDR revision, that branch is intentionally abandoned and superseded by Paid's
native issue graph:

- `Issue#parent_issue_id` / `sub_issues`
- `IssueDependency`
- `ChangeIntent`
- local workflow state fields and labels

This segment therefore does **not** carry a `[ ]` gap for Projects V2 field or
item synchronization. Reintroducing a second hierarchy source of truth would
conflict with the local issue graph that already shipped.

## What this is not

- **Not webhook-first issue detection.** Webhooks accelerate freshness and App
  lifecycle reconciliation, but polling remains the durable issue-discovery
  path.
- **Not App-only auth.** PAT remains a supported fallback when a deployment or
  repository cannot use the GitHub App.
- **Not GitHub Projects V2 sync.** That path is deliberately closed rather than
  deferred.
