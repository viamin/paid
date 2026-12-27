---
parent: PAID
prefix: EXCEPTION-NOTIFY
---

# Low-Level Design: Exception Notification

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment covers the current shipped exception-capture path from RDR-039:
> `exception_notification`, the custom `Paid::ExceptionNotifier`, and the
> terminal-failure hook in `ApplicationJob`.

## Purpose

Paid already had an exception-incident pipeline, but without a global capture
surface most unhandled request/job failures never entered it. The shipped
solution uses `exception_notification` as the capture mechanism and a custom
notifier that serializes exceptions into `HandleExceptionJob`, which then feeds
 the existing incident pipeline asynchronously.

## Custom Notifier Contract

`Paid::ExceptionNotifier#call(exception, options = {})` is the adapter between
`exception_notification` and the incident pipeline.

It:

- resolves the tenant account from explicit `data[:account]` or `Current.account`
- returns `nil` without enqueueing when no account is available
- pins `subsystem` and `project_id` from the top-level data so nested context
  cannot overwrite them
- truncates exception messages to 10,000 characters and backtraces to 20 frames
- enqueues `HandleExceptionJob` instead of running the incident pipeline inline
- swallows its own internal errors and logs `exception_notifier.notify_failed`

The notifier never raises on behalf of the original failure.

## Rack and Job Capture Surfaces

`config/initializers/exception_notification.rb` registers the custom notifier
with `exception_notification` and inserts `ExceptionNotification::Rack` after
`ActionDispatch::ShowExceptions`, placing the notifier inside Rails exception
handling so request-time 500s are observed before the error page is rendered.

`ApplicationJob` is the background-job entry point. Its base
`rescue_from(StandardError)` reports only terminal failures
(`executions >= max_attempts`) through `notify_terminal_failure`, passing the
declared `notification_subsystem`, any `notification_project_id` override, and
the resolved tenant account. `HandleExceptionJob` is explicitly excluded to
avoid recursive notification loops.

## What this is not

- **Not synchronous incident handling.** The notifier enqueues
  `HandleExceptionJob`; it does not classify or file issues inline.
- **Not per-attempt job spam.** Non-terminal retries do not notify; only the
  terminal failure does.
- **Not a replacement for the downstream incident pipeline.** This segment
  covers capture and enqueueing only; incident classification, issue filing,
  and notification fan-out live in their own implementation path.

## Platform-defect routing

The affected project that supplies job context is evidence, not automatically
the repository that owns a repair. A control-plane job may declare a named
platform-defect route in its notification context. `ExceptionHandler` resolves
only known route names against the account's explicitly configured
`platform_defect_project`; the destination must belong to that same account and
have usable GitHub authority. Exception text, backtraces, and arbitrary context
never select a destination.

`ExceptionIncident.project` remains the affected project and preserves the
occurrence trace. `filing_project` records the independently routed repository.
If the configured destination is absent or unauthorized, the incident remains
notified and routing is logged as unresolved; it is never filed into the
affected project as a fallback. A recorded issue number is scoped to its
`filing_project`; routing changes therefore refuse to comment until an
authorized transfer reconciles both the destination and issue pointer.

## Incident repair targets

An automatically filed incident begins with a pending repair-target marker.
Before a coding run, the trusted issue-analysis path routes that source through
the existing enhancement agent. The agent grounds one assessable target in the
incident and owning repository intent, and Paid replaces the marker in the
source issue. The source-body revision then binds ordinary acceptance auditing.
Validate the enhancement comment and required questions before replacing the
pending marker locally or on the provider. Rejected output must leave that
marker intact so a retry still requires an assessable target. A missing marker in
the fresh provider body also refuses publication without changing either body;
the local pending marker continues to block implementation.

When context cannot support a recovery claim, the target is a specific
clarification or technical investigation with an owner and release condition.
For legacy merged incident repairs, closeout receives the preserved incident
as provenance and derives a bounded target during its ordinary semantic audit;
it does not alter the original incident, manufacture recovery evidence, or
start another coding run.
