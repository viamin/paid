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

- [x] **EXCEPTION-NOTIFY-005** — When a control-plane job explicitly declares
  a known platform-defect route while processing an external project, the
  system SHALL retain that external project and occurrence trace as incident
  evidence while filing only to the account's tenant-authorized configured
  platform destination; it SHALL NOT derive a destination from exception text
  or backtrace content.
  *Code:* `app/jobs/run_collectors_job.rb`,
  `app/services/exception_handler/platform_defect_router.rb`,
  `app/services/exception_handler/handle.rb`.
  *Test:* `spec/services/exception_handler/handle_spec.rb`.

- [x] **EXCEPTION-NOTIFY-006** — When a declared platform-defect destination
  is absent, unauthorized, or differs from an incident's reconciled filing
  destination, the system SHALL record unresolved routing without filing or
  commenting in another repository. An authorized transfer SHALL reconcile the
  incident's filing-project and issue pointer before later occurrences comment
  on that destination.
  *Code:* `app/services/exception_handler/platform_defect_router.rb`,
  `app/services/exception_handler/issue_filer.rb`.
  *Test:* `spec/services/exception_handler/handle_spec.rb`,
  `spec/services/exception_handler/issue_filer_spec.rb`.
