# EARS Specs: GitHub Sync and Auth

> Testable claims for GitHub polling, caching, and credential resolution.
> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r GITHUB-SYNC-001`).

- [x] **GITHUB-SYNC-001** — When an active project is connected to GitHub, the
  system SHALL run a polling workflow that repeatedly fetches GitHub issues,
  reconciles them into Paid's local issue state, and advances an incremental
  sync watermark so future polls do not reprocess the entire repository.
  *Code:* `app/services/project_workflow_manager.rb`,
  `app/temporal/workflows/git_hub_poll_workflow.rb`,
  `app/temporal/activities/fetch_issues_activity.rb`.
  *Test:* `spec/services/project_workflow_manager_spec.rb`,
  `spec/temporal/activities/fetch_issues_activity_spec.rb`.

- [x] **GITHUB-SYNC-002** — When GitHub sends issue, PR, review, comment, or
  push webhooks for a known project, the system SHALL invalidate the matching
  cached GitHub objects so subsequent reads refresh the affected issue, pull
  request, or repository metadata without waiting for a full cache expiry.
  *Code:* `app/services/github/cache_invalidator.rb`.
  *Test:* `spec/services/github/cache_invalidator_spec.rb`.

- [x] **GITHUB-SYNC-003** — When a project resolves its GitHub credential, the
  system SHALL return an installation token for an active App-backed project,
  SHALL return the PAT for an active PAT-backed project, and SHALL return `nil`
  for inactive or missing credentials rather than falling back silently.
  *Code:* `app/models/project.rb`.
  *Test:* `spec/models/project_spec.rb`.

- [x] **GITHUB-SYNC-004** — When the GitHub App install callback arrives with a
  verified state token or an operator-owned self-hosted setup redirect, the
  system SHALL persist a `PendingInstallClaim` for the `(account,
  installation_id)` pair and SHALL enqueue `Github::Installations::SyncJob`;
  callbacks without a trusted signal SHALL not create a claim.
  *Code:* `app/controllers/github_app/installations_controller.rb`,
  `app/models/pending_install_claim.rb`.
  *Test:* `spec/requests/github_app/installations_spec.rb`.

- [x] **GITHUB-SYNC-005** — When `Github::Installations::SyncJob` processes an
  App callback, the system SHALL bind the installation only when a trusted
  server-side signal exists (active claim, existing installation row, or
  project-owner match) and SHALL otherwise refuse the bind so the signed
  webhook remains the authoritative recovery path.
  *Code:* `app/jobs/github/installations/sync_job.rb`.
  *Test:* `spec/jobs/github/installations/sync_job_spec.rb`.

- [x] **GITHUB-SYNC-006** — When a signed GitHub App installation webhook is
  received, the system SHALL verify the webhook secret, resolve the owning
  account conservatively, persist installation lifecycle and repository-grant
  changes, and consume any matching active `PendingInstallClaim` once the local
  `GithubInstallation` row is established.
  *Code:* `app/controllers/api/github_app/webhooks_controller.rb`,
  `app/services/github/installations/account_resolver.rb`,
  `app/services/github/installations/upserter.rb`.
  *Test:* `spec/requests/github_app/webhooks_spec.rb`.

- [x] **GITHUB-SYNC-007** — When an operator configures a self-hosted GitHub
  App through the manifest flow, the system SHALL generate an install manifest,
  exchange GitHub's one-time setup code for App credentials, and SHALL either
  persist those credentials or surface the one-time manual instructions instead
  of discarding them.
  *Code:* `app/controllers/admin/github_app/setup_controller.rb`.
  *Test:* `spec/requests/admin/github_app/setup_spec.rb`.

- [x] **GITHUB-SYNC-010** — When a browser-initiated GitHub App install or
  self-hosted manifest registration redirect is emitted, the system SHALL
  construct only `https://github.com` destinations for the expected GitHub App
  install or manifest paths, and SHALL fail closed instead of redirecting to
  any other host or path.
  *Code:* `app/controllers/github_app/installations_controller.rb`,
  `app/controllers/admin/github_app/setup_controller.rb`,
  `app/services/github/app_registry.rb`.
  *Test:* `spec/requests/github_app/installations_spec.rb`,
  `spec/requests/admin/github_app/setup_spec.rb`,
  `spec/services/github/app_registry_spec.rb`.

- [x] **GITHUB-SYNC-008** — When the hourly issue reconciliation runs, the
  system SHALL re-fetch and re-upsert every locally-open issue whose
  `github_updated_at` predates the watermark and has not been reconciled since
  its last GitHub update, so that missed label changes (e.g., a skip label
  removed on GitHub) are corrected without waiting for the issue to be updated
  on GitHub. Each issue SHALL be reconciled at most once per change; the
  system tracks a per-issue `reconciled_at` timestamp so that issues already
  verified are not re-fetched on subsequent cycles. Per-issue API failures
  SHALL be logged and SHALL NOT abort the full sync.
  *Code:* `app/temporal/activities/fetch_issues_activity.rb`.
  *Test:* `spec/temporal/activities/fetch_issues_activity_spec.rb`.

- [x] **GITHUB-SYNC-009** — When a project is read through the chat-accessible
  project-details surface, the system SHALL expose sanitized GitHub
  credential/webhook diagnostics for that project, including credential mode,
  installation or PAT health, webhook-secret presence, PAT push-fallback
  status, recent permission-related failure reason codes/messages, and a next
  recommended action for common blockers, while excluding raw tokens, webhook
  secrets, installation tokens, request bodies, stack traces, and cross-tenant
  data.
  *Code:* `app/services/projects/github_diagnostics.rb`,
  `app/mcp/tools/get_project.rb`.
  *Test:* `spec/services/projects/github_diagnostics_spec.rb`,
  `spec/mcp/tools/get_project_spec.rb`.

- [x] **GITHUB-SYNC-011** — When callers use the plain repository/issue/git
  operations exposed by `GithubClient`, the system SHALL provide those
  pass-throughs through one delegated wrapper that preserves `GithubClient`'s
  error translation contract, so the class does not duplicate per-method
  Octokit rescue boilerplate while callers still receive `GithubClient::*`
  errors rather than raw Octokit exceptions.
  *Code:* `app/services/github_client.rb`.
  *Test:* `spec/services/github_client_spec.rb`.

- [x] **GITHUB-SYNC-021** — When CI diagnosis retrieves an Actions job log,
  the system SHALL authenticate only the GitHub API request that obtains the
  signed log location. It SHALL fetch only an HTTPS Azure Blob signed location
  from the approved host boundary without an `Authorization` header, with
  bounded time and response size. Unsupported or hostile locations, redirects,
  expired or failed downloads, and oversized logs SHALL remain unavailable and
  SHALL surface through the existing CI diagnostic failure path without logging
  credentials or signed query strings. The project-scoped client and its normal
  PAT fallback/error attribution remain authoritative for the GitHub API hop.
  Rate-limited API responses SHALL honor `Retry-After`, any exhausted primary
  quota reset, and the existing one-minute fallback when no valid deadline is
  available; a non-exhausted primary reset SHALL NOT extend a secondary hold.
  *Code:* `app/services/github_client.rb`, `app/services/ci/failure_context.rb`.
  *Test:* `spec/services/github_client_spec.rb`,
  `spec/services/github_client/with_fallback_spec.rb`,
  `spec/services/ci/failure_context_spec.rb`.

- [x] **GITHUB-SYNC-012** — During GitHub sync, the system SHALL reconcile
  every open issue or pull request with a configured needs-input label and persisted
  clarification questions whose `paid_state` has drifted away from
  `needs_input`, restoring `needs_input` and logging the repair unless a
  paused `create_feature` run with a recorded clarification round still owns
  that wait. This makes the existing inbox answer flow authoritative for
  orphaned clarification gates, including rows absent from an incremental
  response (#3992). When a trusted user applies a needs-input label to an item
  without persisted clarifying questions, the sync SHALL instead remove that
  orphaned label, leave the item's Paid state unchanged, post an explanation of
  the supported flows, and log the cleanup. Labels last applied by Paid or an
  untrusted user SHALL remain untouched (#3988). Historical reconciliation
  SHALL use bounded batches and persist a completed evaluation so normal polls
  do not repeatedly fetch unchanged issues' label-event histories.
  *Code:* `app/temporal/activities/fetch_issues_activity.rb`.
  *Test:* `spec/temporal/activities/fetch_issues_activity_spec.rb`.

- [x] **GITHUB-SYNC-014** — During GitHub sync, the system SHALL apply the
  needs-input label-removal, enhancement recheck, questionless-needs-input, and
  state-drift repair paths to both open issues and open pull requests. The hourly
  reconciliation sweep SHALL include an open pull request confirmed by the
  pull-request sweep in the questionless-repair candidates even when the
  incremental issue response did not include it. Closed pull requests SHALL
  remain excluded from those repair paths.
  *Code:* `app/temporal/activities/fetch_issues_activity.rb`.
  *Test:* `spec/temporal/activities/fetch_issues_activity_spec.rb`.

- [x] **GITHUB-SYNC-013** — When a signed GitHub `issues` webhook reports an
  `edited` or `reopened` action, the system SHALL evaluate the webhook sender
  against the project's explicit case-insensitive human GitHub allowlist. The
  implicit Paid App bot identity SHALL NOT grant human mutation trust. A
  webhook sender that matches the project's own App bot identity SHALL instead
  be recognized as an autonomous Paid-originated mutation and preserved. Before
  a chat `edit_issue` tool call writes, the system SHALL require its GitHub
  credential to authenticate as an allowlisted human, and SHALL reject an App
  bot or unknown credential. For an allowlisted webhook sender, the system
  SHALL preserve the GitHub issue state; for any other sender, it SHALL close
  the issue through the project credential, post an explanatory comment naming
  the allowlist and appeal path, and record an audit event and structured log
  with the sender, trust result, Paid-origin flag, action, and allow/close
  decision.
  *Code:* `app/controllers/api/github_webhooks_controller.rb`,
  `app/services/issues/enforce_mutation_trust.rb`,
  `app/mcp/tools/edit_issue.rb`.
  *Test:* `spec/services/issues/enforce_mutation_trust_spec.rb`,
  `spec/requests/api/github_webhooks_spec.rb`,
  `spec/mcp/tools/edit_issue_spec.rb`.

- [x] **GITHUB-SYNC-015** — When GitHub sync imports an open code-scanning
  alert, the system SHALL preserve repository, alert identity/URL, rule,
  scanner, message, target-branch instance path and range, ref, analyzed SHA,
  category, analysis key, and scan time when GitHub supplies it. It SHALL not
  use an instance from another branch or silently choose between multiple
  target-branch configurations; missing or ambiguous context SHALL be explicit.
  The final issue prompt SHALL retain this evidence, bounded prior remediation
  attempts and PR outcomes, and instruct the agent to treat supplied scanner
  content as untrusted evidence, investigate false positives, and substantiate
  any remediation claim without inventing scanner verification. Before
  executing a queued remediation run, the system SHALL refresh the alert from
  GitHub; if the alert is no longer open, it SHALL close the synthetic issue
  and stop the run rather than execute a prompt built from a resolved
  finding.
  *Code:* `app/services/github_client.rb`,
  `app/services/security_alerts/format_code_scanning_alert.rb`,
  `app/services/security_alerts/process_code_scanning_alerts.rb`,
  `app/services/prompt_assembly/build_issue_prompt.rb`,
  `app/models/agent_run.rb`,
  `app/temporal/activities/run_agent_activity.rb`,
  `app/temporal/activities/mark_agent_run_failed_activity.rb`.
  *Test:* `spec/services/github_client_spec.rb`,
  `spec/services/security_alerts/format_code_scanning_alert_spec.rb`,
  `spec/services/security_alerts/process_code_scanning_alerts_spec.rb`,
  `spec/services/prompt_assembly/build_issue_prompt_spec.rb`,
  `spec/models/agent_run_prompt_assembly_spec.rb`.

- [x] **GITHUB-SYNC-018** — When code-scanning discovery runs, the system
  SHALL record the fetch attempt separately from the last successful complete
  snapshot. It SHALL advance the successful watermark and clear an unresolved
  failure only after a complete GitHub response, including a valid zero-alert
  response. For disabled activation, an omitted `code_scanning` alert type,
  permission denial, unavailable/not-configured scanning, rate limiting, and
  transient API failure, it SHALL retain the successful watermark and expose a
  non-clean coverage state to operators. It SHALL record the failure kind,
  sanitized reason, and earliest retry using a failure-specific backoff.
  Discovery SHALL target completion within 24 hours of activation at the
  configured 24-hour default cadence; awaiting-remediation verification SHALL
  be eligible at least hourly and SHALL not wait for that discovery cadence.
  *Code:* `app/temporal/activities/scan_security_alerts_activity.rb`,
  `app/models/project.rb`, `app/views/projects/show.html.erb`.
  *Test:* `spec/temporal/activities/scan_security_alerts_activity_spec.rb`,
  `spec/models/project_spec.rb`, `spec/requests/projects_spec.rb`.

- [x] **GITHUB-SYNC-020** — Before completing repository import, and when an
  operator enables or refreshes code-scanning, the system SHALL query the
  repository's code-scanning alerts with the project's resolved GitHub
  credential. When GitHub explicitly states that code scanning is unsupported,
  unavailable, not enabled, or requires Advanced Security to be enabled for the
  repository, the system SHALL remove only `code_scanning`
  from the project's selected security alert types, preserve other selections,
  findings, remediation evidence, and the last successful scan watermark, and
  show the sanitized reason beside the setting. The operator SHALL be able to
  refresh availability and explicitly restore the selection after GitHub is
  configured. Permission denials, rate limits, transient failures, and
  ambiguous responses SHALL remain distinct and SHALL NOT disable the option.
  A later explicit unavailable result during discovery SHALL apply the same
  behavior.
  *Code:* `SecurityAlerts::CodeScanningAvailability`,
  `ProjectsController`, `Activities::ScanSecurityAlertsActivity`.
  *Test:* `spec/services/security_alerts/code_scanning_availability_spec.rb`,
  `spec/requests/projects_spec.rb`,
  `spec/temporal/activities/scan_security_alerts_activity_spec.rb`.

- [x] **GITHUB-SYNC-019** — Code-scanning reconciliation SHALL act only on an
  authoritative, complete snapshot explicitly scoped to the repository, target
  branch, and all scanner configurations. A partial, failed, filtered, or
  differently scoped response SHALL not close a synthetic finding. Resolution
  SHALL retain GitHub's fixed, dismissed, or other disposition plus available
  reason and evidence; an omitted finding with no explicit state SHALL remain
  unresolved/unknown rather than being treated as fixed. A dismissed finding
  may close the upstream work item but SHALL not be presented as a verified
  code remediation: its linked remediation attempt SHALL record the
  authoritative conclusion separately as `upstream_resolved`, not
  `verified_fixed` or retryable missing evidence. A later open scanner observation SHALL preserve prior
  attempts and record a recurrence rather than erase verification history.
  Before an agent remediates an open synthetic code-scanning issue, the system
  SHALL refresh and require authoritative open
  alert identity, target branch, analyzed commit, scanner configuration, and
  one unambiguous target-branch location. It SHALL require either an excerpt
  read at that commit or a verified alternative source-read path at that
  commit. Fetch, permission, configuration, missing-source, stale-custom-prompt,
  and ambiguous-evidence failures SHALL park the issue in manual review with a
  diagnostic and SHALL prevent execution; the parking and its diagnostic SHALL
  survive run failure finalization rather than degrading to a generic failed
  state. Resolved and dismissed alerts SHALL instead stop as resolved. Transient
  GitHub failures SHALL use bounded client retry; permission and configuration
  failures SHALL surface without retry.
  *Code:* `app/services/github_client.rb`,
  `app/services/security_alerts/code_scanning_snapshot.rb`,
  `app/services/security_alerts/reconcile_resolved.rb`,
  `app/services/prompt_assembly/build_issue_prompt.rb`, `app/models/agent_run.rb`,
  `app/temporal/activities/run_agent_activity.rb`,
  `app/temporal/activities/mark_agent_run_failed_activity.rb`.
  *Test:* `spec/services/github_client_spec.rb`,
  `spec/services/security_alerts/reconcile_resolved_spec.rb`,
  `spec/services/security_alerts/process_code_scanning_alerts_spec.rb`,
  `spec/services/security_alerts/verify_remediation_attempt_spec.rb`,
  `spec/services/security_alerts/verify_merged_remediation_attempts_spec.rb`,
  `spec/services/prompt_assembly/build_issue_prompt_spec.rb`,
  `spec/models/agent_run_prompt_assembly_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`,
  `spec/temporal/activities/mark_agent_run_failed_activity_spec.rb`.

- [x] **DEPENDABOT-COVERAGE-001** — When a security scan runs, the system
  SHALL reconcile each open Dependabot alert into a durable record keyed by
  repository alert number and dependency/advisory identity. It SHALL retain
  alert/advisory evidence and only link remediation PRs supplied by
  authoritative evidence. An open PR SHALL be coverage but not proof of a
  fix; closed-unmerged PRs, merged-but-still-open alerts, pinned vulnerable
  resolutions, unavailable fixes, incompatible constraints, new alerts, and
  unknown reasons SHALL remain visible. A verified reason SHALL be reported
  only when evidence supplies it; otherwise it SHALL be `unknown`. After a
  seven-day grace period uncovered alerts SHALL escalate; an escalation SHALL
  clear its blocking notification once the alert regains coverage, is accepted,
  or disappears from the authoritative snapshot. Accepted alerts SHALL
  retain owner, reason, and expiry; removing an acceptance's owner (by
  deleting that operator) SHALL end the acceptance and return the alert to
  the uncovered escalation path with a fresh grace period rather than leave
  an ownerless acceptance. Dependabot scans SHALL respect the configured
  security scan interval, and a permission failure SHALL back off for one hour
  before retrying or re-arming its visible coverage failure. Permission or
  ingestion failures SHALL be visible coverage failures that resolve once a
  scan succeeds again or Dependabot scanning is disabled. A Dependabot
  ingestion or permission failure SHALL NOT prevent the independent
  code-scanning scan from running in the same poll cycle.
  *Code:* `app/services/github_client.rb`,
  `app/services/security_alerts/process_dependabot_alerts.rb`,
  `app/models/user.rb`,
  `app/temporal/activities/scan_security_alerts_activity.rb`.
  *Test:* `spec/services/security_alerts/process_dependabot_alerts_spec.rb`,
  `spec/models/user_spec.rb`,
  `spec/temporal/activities/scan_security_alerts_activity_spec.rb`.

- [x] **DEPENDABOT-COVERAGE-002** — When GitHub explicitly reports that
  Dependabot alerts are disabled for a selected repository, Paid SHALL present
  that repository configuration separately from credential permission failure.
  It SHALL offer only a project-authorized user an explicit enable action;
  selecting a Dependabot scan SHALL NOT enable repository alerts. The action
  SHALL use the resolved project client and its configured App/PAT fallback to
  request vulnerability-alert enablement, explain that this enables the
  dependency graph but not automatic security-update pull requests, record the
  actor and repository, and verify both the enabled setting and alert discovery
  before resolving the ingestion notification. An already-enabled repository
  SHALL skip the enable write; any write, verification, or discovery permission
  failure SHALL retain a useful GitHub settings route and the visible warning.
  *Code:* `app/services/github_client.rb`,
  `app/services/security_alerts/enable_dependabot_alerts.rb`,
  `app/temporal/activities/scan_security_alerts_activity.rb`,
  `app/controllers/projects_controller.rb`,
  `app/models/project.rb`,
  `app/models/account_activity_event.rb`.
  *Test:* `spec/services/github_client_spec.rb`,
  `spec/services/security_alerts/enable_dependabot_alerts_spec.rb`,
  `spec/system/projects/dependabot_alert_enablement_spec.rb`,
  `spec/requests/projects_spec.rb`,
  `spec/models/project_spec.rb`,
  `spec/models/account_activity_event_spec.rb`.

- [x] **GITHUB-SYNC-017** — When an App-backed project has an active PAT
  fallback and a GitHub API operation fails because the App cannot access the
  resource, the system SHALL retry that operation once with the PAT, including
  GraphQL permission failures, statusless workflow-permission rejections, and
  repository configuration writes. No
  application-mediated GitHub operation SHALL unwrap the project client to
  bypass the fallback. A mutation that requires a trusted human GitHub identity
  SHALL execute with the credential selected by its trust gate; it SHALL select
  the allowlisted fallback PAT directly when the primary App is untrusted, and
  SHALL otherwise preserve primary-first fallback behavior.
  *Code:* `app/services/github_client/with_fallback.rb`,
  `app/services/github_client.rb`, `app/mcp/tools/edit_issue.rb`,
  `app/services/projects/screenshots/commit_config.rb`.
  *Test:* `spec/services/github_client/with_fallback_spec.rb`,
  `spec/services/github_client_spec.rb`, `spec/mcp/tools/edit_issue_spec.rb`,
  `spec/services/projects/screenshots/commit_config_spec.rb`.

- [x] **GITHUB-SYNC-014** — When GitHub sync changes a non-PR issue from
  closed to open, the system SHALL park it in `manual_review` with an explicit
  reopen-review reason so renewed work is visible without bypassing validation
  of the prior closure and current intent.
  *Test:* `spec/services/issues/upsert_from_github_spec.rb`.
  *Code:* `app/services/issues/upsert_from_github.rb`, `app/models/issue.rb`.

- [x] **GITHUB-SYNC-016** — When sync finds an open issue with a stale
  `completed` or `recommend_close` state whose source `create_pr` run's pull
  request lacks a GitHub closing reference to that issue, it SHALL NOT apply
  or retain the recommend-close label solely from that bookkeeping. It SHALL
  retain a genuine source-PR closing reference unchanged. For an open or draft
  non-closing source PR, it SHALL remove any stale recommend-close label before
  parking the issue in `manual_review` with the linked PR and its exact
  review-or-merge action, except when the producing run matches the source
  PR's repository-qualified URL and has a persisted, gap-free
  `awaiting_final_audit` source-closure assessment with a current intent
  revision, only satisfied or unknown criteria, and at least one
  unknown criterion: in that case it SHALL move the source issue to `analyzed`,
  which remains blocking to dependencies while leaving PR review and merge to
  the existing PR pipeline, including releasing a prior sync-created
  manual-review hold for that same PR. A changed issue intent SHALL
  remain in manual review with that change named in the reason; changed
  closeout evidence SHALL remain eligible for the post-merge acceptance audit.
  For a merged non-closing
  source PR, it SHALL remove any stale recommend-close label before moving the
  issue to `analyzed`, which remains blocking to dependencies and exposes the
  existing bounded, report-only acceptance-audit path. A failed label removal
  SHALL leave the existing state intact; an operator's explicit label-removal
  reset remains authoritative. Repeated sync SHALL be idempotent and SHALL not
  make a synchronous semantic assessment or close the GitHub issue.
  *Test:* `spec/temporal/activities/fetch_issues_activity_spec.rb`.
  *Code:* `app/temporal/activities/fetch_issues_activity.rb`.

- [x] **GITHUB-SYNC-022** — During project synchronization, the system SHALL reconcile at most 50 unresolved closed PR targets referenced by open same-account prerequisites, including targets outside the issue update window and without staged-closeout enrollment. It SHALL use the target project's authorized client and repository-qualified typed merge evidence, retain local project bindings, reject unavailable or conflicting identities and closed-unmerged responses, honor rate budgets, stop between requests after ten seconds, and retry observations no sooner than one hour in oldest-observation order. Verified targets SHALL leave the candidate set; repeated reconciliation SHALL NOT create duplicate audits or establish criterion fulfillment or deployment.
