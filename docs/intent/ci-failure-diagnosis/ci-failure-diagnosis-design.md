---
parent: PAID
prefix: CI-DIAGNOSIS
---

# Low-Level Design: CI Failure Diagnosis

## Purpose

A CI repair agent receives the failure context that Paid assembles from
GitHub: the failed check's reported output, the job log, and the workflow
configuration active on the branch. The agent can only reason about what the
context shows, so the context must describe *observed* failures, stay inside a
bounded budget, and never present an incidental mention of a symptom as an
established cause.

This segment owns the shared diagnosis component (`Ci::LogExtractor`,
`Ci::FailureContext`) and the guidance that renders it for a repair prompt
(`Prompts::BuildForPr`). It does not own the repair workflow itself, the
default-branch recovery episode, or the semantic judgement of what a failure
means.

## Repair context sources

| Source | What it is | How it is reduced |
| --- | --- | --- |
| Check reported output | GitHub's own title, summary and text for the check run | Kept as reported, bounded by the remaining context budget |
| Job log | The Actions job log for the failed step | Reduced to observed failure evidence inside the context budget |
| Workflow configuration | The workflow files that ran, pinned to the branch revision | Reduced to a fenced excerpt inside the aggregate workflow budget |

The failed checks, their conclusions and their names stay in the rendered
context, so the agent can tell which check failed before it reads any output.

## Observed failure evidence

`Ci::LogExtractor` reduces a job log to prompt-sized failure evidence.

- A runner that echoes a shell command definition is showing the workflow's
  own source, not a failure. A definition block (`name() {` … `}`) is removed
  from the reported context and replaced with a marker, so its wording is
  never read as an observed failure. An unterminated definition is left
  untouched, so no log content is ever dropped.
- Error-like lines are selected with a small context window, and the selected
  windows are merged.
- When the selected evidence exceeds the budget, the most recent window is
  kept: a CI runner reports its failure summary at the end of the log, so
  truncating from the front preserves the assertion output that identifies the
  failure and drops earlier setup noise.
- Truncation is always marked.

## Failure signals

`Ci::FailureContext` classifies the extracted context into coarse signals —
database, environment, dependency, service, timeout — that point a repair
agent at the area worth checking first.

A signal requires an unambiguous marker of its type. An incidental mention of
a symptom is not a signal: wording such as "timed out or failed" appears in
retry warnings and echoed commands, so only an explicit timeout marker
(exception, socket error, expired deadline, elapsed bounded wait) counts as a
timeout signal. The extracted context is the only classification input, so
content that never reaches the context cannot produce a signal.

Signals are rendered as leads to confirm, not as diagnoses. The rendered
guidance states that the signals come from pattern matching over the extracted
output and must be checked against the failing step. The semantic judgement —
what actually failed and why — stays with the repair agent.

## Workflow configuration excerpt

The workflow excerpt is bounded by one aggregate character budget that counts
everything the rendered section contains: the file heading, the code fence, the
separators between files, and the truncation marker. An oversized first file
is truncated to what the budget allows instead of being appended whole, and
each later file consumes only what remains. A truncated file is marked inside
its fence, so the excerpt stays readable and the reader can tell that content
is missing.

## Safety and failure behavior

- Secrets are redacted from the reported check output, the job log and the
  workflow excerpt before anything is rendered.
- Invalid encodings are normalized instead of raising, for both log and
  workflow content.
- Workflow content is fetched at the requested revision, so the excerpt
  describes the branch under repair rather than the default branch.
- A GitHub fetch failure degrades to an unavailable excerpt with a structured
  warning. Absence of evidence is reported as absence, never as a diagnosis.

## Decisions & Alternatives

| Decision | Chosen | Alternatives Considered | Rationale |
|----------|--------|------------------------|-----------|
| How to separate an echoed command definition from an observed failure | Remove the definition block from the reported context and mark it | Keep the block and rely on narrower failure patterns | The excerpt is read by an agent, not only by the classifier. Leaving the wording in place invites the same misreading the patterns would prevent |
| Which end of the log survives the budget | The most recent window | The earliest window | Runners report the failure summary last; an earlier window buried the assertion output that identified the failure |
| How a timeout signal is recognised | Only an unambiguous timeout marker | Any mention of "timed out" | Retry warnings and echoed commands use the same wording as real timeouts, so the broad form invented causes |
| How failure signals reach the agent | Rendered as unconfirmed leads | Rendered as established causes | The signals come from pattern matching; the agent confirms them against the failing step |
| Where the workflow budget is enforced | One aggregate budget over headings, fences, separators and markers | A per-file budget | A per-file budget let the first file exceed the aggregate limit and produced contexts orders of magnitude larger than intended |
| Where semantic diagnosis happens | In the repair agent | In a new diagnosis service | The evidence is mechanical to collect; only the meaning needs judgement, and the repair agent already receives the context |

## Open Questions & Future Decisions

### Resolved

1. ✅ The workflow excerpt budget is enforced as one aggregate limit rather
   than a per-file limit, so an oversized first file cannot dominate the
   context.
2. ✅ The reported check output is reduced separately from the job log, so the
   account GitHub itself gives of the failure survives even when the log
   fills the budget.

### Deferred

1. Whether the repair agent should be asked to report the failure type it
   concluded, for later measurement of signal accuracy.

## References

- [`docs/intent/main-ci-recovery/`](../main-ci-recovery/) — default-branch CI
  recovery episodes and their repair prompts.
- [`docs/intent/prompt-assembly/`](../prompt-assembly/) — trust levels and
  quarantine for the rendered CI failures section.
- [`docs/intent/github-sync-and-auth/`](../github-sync-and-auth/) — the
  authenticated, bounded Actions job-log download this segment consumes.
