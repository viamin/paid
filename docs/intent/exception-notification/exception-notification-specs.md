# EARS Specs: Exception Notification

> Testable claims for the shipped exception-notification capture path from
> RDR-039. Status markers: `[x]` implemented · `[ ]` active gap · `[D]`
> deferred. Each ID is a grep target across specs, tests, and code
> (`grep -r EXCEPTION-NOTIFY-001`).

- [x] **EXCEPTION-NOTIFY-001** — When the custom exception notifier receives
  an exception and an account is available, it SHALL enqueue `HandleExceptionJob`
  with the serialized exception class, a message truncated to 10,000
  characters, a backtrace truncated to 20 frames, and pinned subsystem/project
  context.
  *Code:* `lib/paid/exception_notifier.rb`.
  *Test:* `spec/lib/paid/exception_notifier_spec.rb`.

- [x] **EXCEPTION-NOTIFY-002** — When the custom notifier has no account
  context, it SHALL return `nil` without enqueueing; and when the notifier
  itself fails internally, it SHALL swallow that failure and log
  `exception_notifier.notify_failed`.
  *Code:* `lib/paid/exception_notifier.rb`.
  *Test:* `spec/lib/paid/exception_notifier_spec.rb`.

- [x] **EXCEPTION-NOTIFY-003** — `ApplicationJob` SHALL notify terminal
  background-job failures through `Paid::ExceptionNotifier` using the job's
  declared subsystem/project context, SHALL skip notification on non-terminal
  retries, and SHALL never notify recursively for `HandleExceptionJob`.
  *Code:* `app/jobs/application_job.rb`.
  *Test:* `spec/jobs/application_job_spec.rb`,
  `spec/integration/exception_notification_integration_spec.rb`.

- [x] **EXCEPTION-NOTIFY-004** — The request capture surface SHALL register
  the custom notifier with `ExceptionNotification::Rack` so a web-request
  exception can be attributed to `Current.account` and converted into a queued
  `HandleExceptionJob`.
  *Code:* `config/initializers/exception_notification.rb`.
  *Test:* `spec/integration/exception_notification/rack_spec.rb`.

- [x] **EXCEPTION-NOTIFY-006** — When a control-plane job explicitly declares
  a known platform-defect route while processing an external project, the
  system SHALL retain that external project and occurrence trace as incident
  evidence while filing only to the account's tenant-authorized configured
  platform destination; it SHALL NOT derive a destination from exception text
  or backtrace content.
  *Code:* `app/jobs/run_collectors_job.rb`,
  `app/services/exception_handler/platform_defect_router.rb`,
  `app/services/exception_handler/handle.rb`.
  *Test:* `spec/services/exception_handler/handle_spec.rb`.

- [x] **EXCEPTION-NOTIFY-007** — When a declared platform-defect destination
  is absent, unauthorized, or differs from an incident's reconciled filing
  destination, the system SHALL record unresolved routing without filing or
  commenting in another repository. An authorized transfer SHALL reconcile the
  incident's filing-project and issue pointer before later occurrences comment
  on that destination.
  *Code:* `app/services/exception_handler/platform_defect_router.rb`,
  `app/services/exception_handler/issue_filer.rb`.
  *Test:* `spec/services/exception_handler/handle_spec.rb`,
  `spec/services/exception_handler/issue_filer_spec.rb`.
- [x] **EXCEPTION-NOTIFY-005** — When Paid files an allowlisted exception
  incident as an issue, it SHALL require the trusted issue-analysis and
  enhancement path to record a revision-bound, assessable repair target before
  implementation. The target SHALL be grounded by the agent in incident and
  owning-intent context; when that context is insufficient it SHALL instead be
  a specific clarification or technical investigation with an owner and
  release condition. Legacy merged incident issues MAY receive a bounded target
  only through normal closeout assessment using preserved incident provenance;
  that reconciliation SHALL preserve the incident, producer, merged revision,
  and assessment history and SHALL NOT claim live recovery or start a coding
  run. Invalid enhancement output SHALL preserve the pending marker locally
  and on the provider until required clarification questions are validated.
  If the provider no longer contains the pending marker, target publication
  SHALL preserve both bodies and leave the local pending gate intact.
  *Code:* `app/services/exception_handler/issue_filer.rb`,
  `app/services/exception_handler/repair_target.rb`,
  `app/temporal/activities/analyze_issue_activity.rb`,
  `app/temporal/activities/enhance_issue_activity.rb`,
  `app/services/partial_closeouts/audit_evidence.rb`.
  *Tests:* `spec/services/exception_handler/issue_filer_spec.rb`,
  `spec/services/exception_handler/repair_target_spec.rb`,
  `spec/services/partial_closeouts/audit_evidence_spec.rb`,
  `spec/temporal/activities/analyze_issue_activity_spec.rb`,
  `spec/temporal/activities/enhance_issue_activity_spec.rb`,
  `spec/migrations/sync_incident_repair_target_prompt_spec.rb`.
