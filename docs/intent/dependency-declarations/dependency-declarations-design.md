---
parent: PAID
prefix: DEPENDENCY-DECLARATIONS
---

# Dependency Declarations

## Context and Design Philosophy

Dependency declarations are a structural contract shared by Auto-Pick's
persisted dependency edges and Auto-Merge's live pull-request gate. Parsing
must fail closed when a declared remote dependency cannot be verified, without
turning unrelated issue references into prerequisites.

## Declaration Grammar

A dependency is authoritative only between standalone HTML comments
`<!-- paid:dependencies:start -->` and `<!-- paid:dependencies:end -->` in the
issue or PR body, or in a trusted comment selected by the existing allowlist.
The Markdown heading is presentation and may follow project conventions.
References elsewhere never create, remove, or satisfy a dependency. Complete
block examples inside Markdown fences or indented code are examples only.

Each body or comment contains at most one complete block. Its list items name
`Implementation of #N`, `Acceptance of #N`, or `Deployment of #N`; qualified
`owner/repo#N` targets are supported. A comma-separated target list and valid
Markdown continuation indentation retain structural list semantics. An optional
em-dash scope explains the capability consumed without turning other references
in that explanation into prerequisites. Bare reference list items and explicit
`Depends on`/`Blocked by` directives inside the block retain conservative
acceptance semantics. `Blocks`, discovery history, ordinary prose and unknown
wording are not declarations and are rejected inside an authoritative block.

A missing block declares nothing new. Synchronization refuses to discard
persisted prerequisites that no bounded declaration names when the item's body
has not been backfilled; it reports the missing migration rather than falling
back to prose parsing. A bounded trusted-comment block is a declaration
surface, so it covers the prerequisites it names and repeated synchronization
of that declaration stays authoritative without a body backfill. Malformed,
nested, duplicate or unmatched bounds fail before any edge mutation.
A parse error is retained as an issue technical gate, excluding the issue from
readiness, automatic selection and dequeue until a complete successful parse
clears it. It is visible on the issue row, uses no human-intervention label,
and cannot be cleared by a stale source revision. Marker-like misspellings
are errors rather than silent declarations of no dependencies.
An explicit empty block declares an empty set. Trusted comment blocks apply in
chronological order: additions retain deployment requirements, removals win
within a comment, later directives may re-add an edge, and an explicit empty
comment block clears the set. Unbounded historical comments are not directives.

Milestone wording is retained with its optional scope in the persisted
declaration contract. Implementation fulfillment is released only by a
revision-bound implementation link: the target issue must have a linked PR
from the same qualified repository, the link must come from producing-run or
GitHub Development evidence (closing/report references are insufficient), and
the PR must be observed closed, merged, and carrying a 40-character merge
revision. A merge alone, a partial/report PR, missing revision, changed
repository identity, or stale/ambiguous link remains blocked. The optional
scope is preserved as evidence context; changing it causes a new declaration
to be evaluated rather than silently reusing an earlier fulfillment claim.

The same typed decision is consumed by readiness, lifecycle/queue admission
and dequeue rechecks, and the live PR merge gate. Acceptance still requires
the declared issue or PR's acceptance state, while deployment remains an
additional post-merge and deployed-state requirement. Acceptance or operating
adoption is never inferred from formatting, issue labels, or a completed run.

An explicit legacy extraction interface exists only for migration previews and
reviewed backfills. Normal synchronization, readiness and merge checking never
use it as a fallback. Backfills compare effective reference/deployment sets
before publication, preserve trusted comment outcomes and qualified bindings,
and separately record intentionally removed context-only edges.

## Shared Consumers

`Issues::ParseDependencies` is the single extraction contract. It persists
Auto-Pick edges when an issue is synchronized and is also called directly by
`PullRequests::DependenciesResolved` with the current PR body and ordered
comment bodies. This prevents a stale association from bypassing an unresolved
live declaration.

When reconciliation republishes persisted dependency declarations, it retains
their repository identity. Targets in the source Paid project render as local
references; tracked targets in another project and unresolved external targets
render as qualified `owner/repo#N` references. Deployment-required edges retain
deployment-aware wording for both reference forms. The renderer reads and changes only the validated block, preserves milestone
and scope wording, and leaves surrounding content byte-identical. A reference
in prose or a fenced example cannot suppress a new declaration. Existing
qualified bindings are not rewritten into local same-number dependencies.
Multi-issue plans carry optional `dependency_milestones` keyed by declared task
index through parsing and publication. Invalid milestones or undeclared indices
are rejected; an absent mapping retains conservative acceptance and its existing
plan identity. Orchestration sub-issue publication renders the same requested
milestone instead of defaulting to acceptance. Retrying a plan with different
milestone choices changes its fingerprint instead of reusing the previous
publication receipt.
Authoritative parsing resolves those declarations through the same issue-target
repository identity. If multiple Paid projects read the same repository, the
qualified declaration keeps an existing tracked edge bound to its project
across synchronization.
Local forms use that same existing binding when they identify the source issue
repository. Publication appends missing declarations; a matching issue number
is not provenance that permits deleting an independent live prerequisite.

For Auto-Merge, a qualified reference outside the current repository remains a
blocking declaration unless its exact normalized owner, repository, and number
match a project tracked by the same account. The gate verifies that tracked
project through its configured provider identity at evaluation time: a closed
issue is resolved, and a pull request is resolved only when merged. Local Paid
state, completed runs, or a sibling relationship never substitute for that
provider result. Missing tracking, inaccessible sources, open issues,
closed-unmerged pull requests, and provider errors remain blocked.

Automatic issue admission uses the same typed prerequisite boundary over the
account-scoped mirror. An open ordinary issue may retain the established
completed or recommend-close exception, but that local workflow state never
resolves a pull request. A pull-request prerequisite resolves only when its
recorded provider lifecycle is closed and merged; open, draft, ready,
closed-unmerged, and incomplete merge evidence remain blocking. Deployment
requirements remain an additional condition after a PR is merged. The shared
contract is consumed by readiness, queue admission and dequeue rechecks,
lifecycle reporting, partial-closeout prerequisite state, and root ranking so
that presentation cannot contradict admission.

Historical missing PR merge metadata is recovered by the bounded GitHub sync
contract (`GITHUB-SYNC-022`). This does not weaken `DEPENDENCY-DECLARATIONS-011`:
only verified closed-and-merged observations release a PR prerequisite.

## Blocking graph invariant

Every `IssueDependency` local-edge write validates the proposed account-scoped
blocking graph. The validation derives and reports the exact cycle path, so it
also covers direct writers and a qualified external declaration when a later
sync resolves it to a tracked issue. A child-to-parent reference remains a
contextual relationship and is excluded from that graph. Parser batches update
their shared adjacency after each accepted edge, so a later item in the same
batch is evaluated against earlier additions.

Take the account transaction lock before checking a target's outgoing edges.
A distinct target with no persisted dependency rows cannot lead back to the
dependent, so that case needs no account-wide graph load. Self references and
targets with any outgoing declaration retain the full cycle check, including
resolved external edges. The lock remains held through the write so opposing
concurrent declarations cannot both use an empty-target result.

## Decisions & Alternatives

| Decision | Chosen | Alternatives Considered | Rationale |
| --- | --- | --- | --- |
| Declaration authority | Explicit comment-delimited block and structural list grammar | Whole-body scanning; heading-only extraction | The author selects the dependency surface, so historical context and acceptance prose cannot silently become gates. |
| Reverse-direction list wording | Reject `Blocks #N` list items as unsupported prerequisites | Reverse the edge; treat the reference as bare | `Blocks` names work gated by the current issue, so reversing it invents a prerequisite and can create a cycle. |
| Consumer contract | One shared extractor | Separate Auto-Pick and Auto-Merge parsers | Both gates must interpret the same declaration text identically. |
| Legacy migration subject attribution | Recognize only an immediately preceding numbered subject followed by a comma and a supported directive | Suppress directives after any earlier issue reference | The bounded punctuation shape captures appositive related-work status without hiding an actual declaration merely because the prose mentions another issue. |
| Cross-project Auto-Merge verification | Resolve only an exact same-account tracked project through its provider identity | Treat a local completed state, arbitrary remote access, or a sibling project as proof | Account-scoped tracking establishes the trusted source; the provider supplies the current lifecycle state and failures fail closed. |
| PR prerequisite fulfillment | Require recorded closed-and-merged evidence for a PR | Treat local Paid completion, recommendation, producer completion, or closed-unmerged state as resolution | A PR is a review artifact whose merge is a separate provider fact; issue workflow states cannot prove it. |
| Implementation prerequisite fulfillment | Require a same-repository implementation link plus merged commit revision | Release on any merged PR, closing/report reference, or partial result | The link identifies the declared implementation scope and the immutable merge revision makes the evidence auditable and stale-safe. |

## References

- `app/services/issues/parse_dependencies.rb`
- `app/services/pull_requests/dependencies_resolved.rb`

The configured Markdown heading remains a presentation choice. Normal parsing
uses the explicit bounds rather than a heading or arbitrary issue prose. The
legacy migration preview retains prior heading and contextual-attribution rules
only to compare effective graphs during a reviewed conversion. Writers use one
shared renderer for additions and selected removals, preserve scope and other
references, and leave surrounding content unchanged.

Description publication validates every input body before the first remote write.
A multi-issue plan validates all task bodies and milestone maps before creating
any task. Appending declarations is refused when an unclosed Markdown code fence
would hide the generated block; ordinary fenced examples remain non-authoritative.
