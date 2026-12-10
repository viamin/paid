# LLD: Priority Label Sync

> parent: docs/high-level-design.md
> prefix: PRIORITY-LABEL-SYNC

## Problem

`CreatePullRequestActivity#inherited_priority_labels` and
`CreateAggregatedPullRequestActivity#add_pr_labels` copy an issue's priority
label (`project.priority_label_names & issue.labels`) onto its pull request
once, at PR creation. If the issue is re-triaged afterward (`P2` → `P1`, or
priority removed), the linked PR keeps the stale label forever — nothing
reacts to an issue label *change*. Anything that reads PR priority (e.g. the
quality-gate priority bypass) then sees the wrong tier (#4249).

`RecoverMissingPullRequestLabelsJob` is not a fit for this: it only adds
labels missing from a *newly created* PR within a 24-hour window, and never
removes a label the PR should no longer carry.

## Design

`Issues::SyncPriorityLabelsToPullRequest` reconciles every open implementation
pull request linked to an issue. Links may be producing-run evidence, a
supported closing reference, or a manual GitHub Development relationship. A PR
may implement several issues; its desired priority is the highest configured
priority present among those issues. Establishing or removing an implementation
link reconciles the PR even when no issue label changed.

Paid records the priority it last inherited on the pull-request row. A pull
request whose only priority label beyond the desired one is that inherited
label is a removal Paid could not complete, not a human's choice, so the
queued retry repairs it. Any other difference is an explicit override that
reconciliation preserves. A manually opened PR whose existing priority has no
Paid provenance is also explicit. Producing-run evidence lets legacy
Paid-created PRs establish provenance during their next reconciliation.

For each pull request it uses the same set difference used at creation time:

- **Desired** = `project.priority_label_names & issue.labels`
- **Current** = `project.priority_label_names & pull_request.labels` (the
  locally synced PR row — the same source of truth `RecoverMissingPullRequestLabelsJob`
  trusts)
- Adds `desired - current`, removes `current - desired`. Only names in
  `project.priority_label_names` are ever touched — non-priority labels
  (human-added or otherwise) are untouched, add-only accumulation is avoided
  on downgrade.

**Trigger**: `Issues::UpsertFromGithub.call` compares the issue's priority
labels before/after every upsert (`previous_labels & priority_names` vs
`new_labels & priority_names`). Only on an actual change does it look up
`issue.associated_paid_pull_request` and invoke the sync — this keeps a bulk
`FetchIssuesActivity` sync from adding a per-issue query for every issue whose
priority label didn't change. Pull-request records (`issue.is_pull_request?`)
are excluded; only a plain issue's priority labels drive this flow.

**Scope**: open pull requests only. A producing `create_pr` run remains durable
source evidence. Body parsing recognizes supported closing references even when
GitHub ignores them for a non-default target branch. The GitHub GraphQL
`closingIssuesReferences` relation supplies repository-qualified Development
links, including manually linked issues. An unavailable relation read preserves
stored Development evidence; a successful empty result removes it. Dependency
declarations and ordinary mentions remain non-implementation references.

**Gating**: `project.inherit_priority_labels?` already folds in the
upstream-mode check (`upstream_feature_enabled?(:pr_labeling)`), so a single
guard covers both "feature disabled" and "PRs target the upstream repo"
(`UPSTREAM-GATE-002`) — the same guard `inherited_priority_labels` uses at
creation time, keeping the two paths symmetric.

**Failure handling**: a `GithubClient::Error` during reconciliation is
logged and swallowed inline, not raised — this runs inside the
`FetchIssuesActivity` sync path and a transient GitHub failure here must not
fail the whole issue sync. Because `UpsertFromGithub` persists the issue's
new labels *before* reconciling, a later sync of the unchanged issue sees no
priority diff and never re-triggers the flow, and
`RecoverMissingPullRequestLabelsJob` only covers newly created PRs within 24
hours — so the inline rescue also enqueues
`Issues::SyncPriorityLabelsToPullRequestJob`, a bounded GoodJob retry
(`retry_on` with polynomial backoff) that re-runs the same idempotent
reconciliation (same guards, same label diff — it no-ops once repaired)
until it applies or the retry policy is exhausted.
Link-change failures enqueue the retry by pull-request ID, so deleting the
final implementation link does not also delete the retry's lookup path.

`PullRequestImplementationLinkBackfillJob` uses the `within_5_minutes`
background tier. It runs at application startup and
reconciles existing open PR rows in tenant-scoped batches. It reuses the normal
GitHub upsert and priority paths, is safe to repeat, and continues each project
with a cursor until its persisted PRs have been visited. It reads each pull
request from `project.issue_target_repository` — the repository the project
reads work items from — so an upstream-targeted project resolves its pull
requests in the upstream repository rather than in its fork.

When that retry policy is exhausted, the job reports the terminal GitHub
failure to the target's owning account. Its argument identifies an issue or
pull request rather than the project or agent-run IDs handled by
`ApplicationJob`'s default
resolver), so it resolves the issue's project and account under system access
for both the job tenant context and the post-callback exception notification.

`GithubClient#remove_labels_from_issue` attempts each removal independently
and reports failures rather than raising. The reconciliation treats a
non-empty `failed` result as a failed write: it persists the labels confirmed
removed together with the labels added, leaves the recorded inherited priority
pointing at the label whose removal failed, and then raises into the same
retry path. This ensures the retry only re-attempts labels that remain stale
rather than repeating successful removals, and the retained inherited priority
keeps the retry from reading that partial write as an explicit override.

## Interplay with PR Label Recovery

`RecoverMissingPullRequestLabelsJob#missing_labels` still re-adds the
*current* issue priority labels to a PR missing them (e.g. after a transient
failure on initial creation) — that stays correct. It does not gain a removal
path; this sync is the only place that removes a stale priority label.

## Code

- `app/services/issues/sync_priority_labels_to_pull_request.rb`
- `app/jobs/issues/sync_priority_labels_to_pull_request_job.rb` (bounded retry
  and terminal failure notification)
- `app/jobs/pull_request_implementation_link_backfill_job.rb`
- `app/services/issues/upsert_from_github.rb` (trigger)

Test: `spec/services/issues/sync_priority_labels_to_pull_request_spec.rb`,
`spec/jobs/issues/sync_priority_labels_to_pull_request_job_spec.rb`,
`spec/services/issues/upsert_from_github_spec.rb`

## Decisions & Alternatives

| Decision | Chosen | Alternatives Considered | Rationale |
|----------|--------|------------------------|-----------|
| Human-applied PR priority label override | Persist the last Paid-inherited priority and preserve a different synchronized PR priority | Always let linked issues win | Durable provenance distinguishes an inherited label from an explicit PR choice without relying on actor identity. |
| Where to hook the reconciliation | `Issues::UpsertFromGithub.call`, gated on an actual priority-label diff | A separate follow-up job polling all open PRs on a cron, like `RecoverMissingPullRequestLabelsJob` | The issue's priority labels change at the point of a GitHub sync; hooking there reacts immediately and avoids an unbounded polling window. A diff guard before the PR lookup keeps bulk syncs from adding an unconditional per-issue query. |
| Explicit PR sources | Persist an implementation-link row per PR/issue evidence | Reuse the singular `parent_issue_id` | A join preserves multiple implementation issues while retaining legacy parent and producing-run provenance. |
| Development-link availability | Preserve stored Development evidence when GitHub cannot return the relation | Treat failure as an empty relation | Unknown evidence must not silently erase a previously observed implementation link. |

## Open Questions & Future Decisions

### Deferred

1. Development-link history before GitHub exposes the relation remains
   unavailable evidence rather than an empty result.
