# EARS Specs: Apple Worker Operator Setup

> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.

- [x] **APPLE-SETUP-001** — When the setup command runs in `--preflight`
  mode, the system SHALL perform only read-only host inspections (no
  host state mutation, no guest execution, no project-code execution) and
  SHALL report, for every check, the precise shell command the operator
  must run when the check fails, except where this checkout ships no executable
  remediation. In that case it SHALL name the expected proof and canonical
  operator-guide section without inventing a command.
  *Tests:* `spec/services/apple_verification/setup/preflight_spec.rb`
  *Code:* `AppleVerification::Setup::Preflight`
- [x] **APPLE-SETUP-002** — When preflight runs, the system SHALL validate
  macOS virtualization permission (`sysctl kern.hv_vmm_present`),
  Tart binary presence and major version, Softnet reachability, the
  approved immutable image identity (recursive SHA-256 over every
  non-hidden file under `<TART_HOME>/vms/<name>/` matched against the
  full `AppleWorkerProfile#image_digest` — `tart list` does not emit
  digests), the Xcode toolchain and accepted license, installed
  Simulator runtimes, the dedicated non-admin guest GUI account posture,
  host-service authentication via `APPLE_VERIFICATION_HOST_URL`/
  `APPLE_VERIFICATION_HOST_TOKEN`, proxy enforcement, and
  operator-configurable capacity (free disk, free memory, active Apple
  VM count, projected guest disk).
  *Tests:* `spec/services/apple_verification/setup/preflight_spec.rb`,
  `spec/services/apple_verification/setup/shell_spec.rb`
  *Code:* `AppleVerification::Setup::Preflight`,
  `AppleVerification::Setup::Shell`
- [x] **APPLE-SETUP-003** — When the setup command runs in `--smoke` mode,
  the system SHALL exercise only the shipped control-plane boundaries
  (`AppleVerification::Lifecycle`, `AppleVerification::HostService`,
  `GuestProtocol`, `AgentRuns::AppleVerification::ValidateGuestRequest`)
  and SHALL record a `gap` (never `pass`) when an upstream mechanism it
  needs is not yet wired in.
  *Tests:* `spec/services/apple_verification/setup/smoke_tests_spec.rb`
  *Code:* `AppleVerification::Setup::SmokeTests`
- [x] **APPLE-SETUP-004** — The smoke suite SHALL prove permitted
  dependency access (a SwiftPM `package resolve` against an
  allow-listed host returns succeeded without `EgressSecurityEvent`),
  host isolation (every diagnostics probe returns `denied`), build/test
  execution on the `viamin/ColorMatching-iOS` reference scheme through
  `GuestProtocol`, app launch against the smoke iOS app, and macOS app
  screenshot capture, each recorded as `passed` only when the observed
  control-plane outcome matches the expectation.
  *Tests:* `spec/services/apple_verification/setup/smoke_tests_spec.rb`
  *Code:* `AppleVerification::Setup::SmokeTests`,
  `AppleVerification::Setup::Smoke::Manifests`
- [x] **APPLE-SETUP-005** — `AppleVerification::Setup::Plan` SHALL
  translate every preflight gap into a numbered manual operator action
  that names the exact shell command(s), or explicitly states that no local
  command is shipped, along with the expected proof of success and the
  canonical guide section the operator should read first; the
  rendered plan SHALL match the Markdown guide so no independently
  maintained duplicate guide is produced.
  *Tests:* `spec/services/apple_verification/setup/plan_spec.rb`
  *Code:* `AppleVerification::Setup::Plan`,
  `AppleVerification::Setup::Report`
- [x] **APPLE-SETUP-006** — The canonical Markdown operator guide SHALL
  cover initial install, profile updates, deprecation/revocation,
  quarantine and return-to-service, recovery, cleanup, and
  troubleshooting; it SHALL state explicitly that routine project use,
  workflow approval, and verification require no guest login and that
  the first-release setup requires no Apple ID; and the guide SHALL be
  the only Markdown operator guide for this capability so no PDF or
  independently maintained duplicate guide is introduced.
  *Tests:* `spec/requests/apple_verification/setup_guide_spec.rb`
  *Code:* `docs/rdrs/apple-worker-operator-guide.md`
- [x] **APPLE-SETUP-007** — The setup driver (`bin/apple-worker-setup`)
  SHALL exit non-zero when any preflight check is in `gap` state or any
  smoke scenario fails, SHALL print warnings as warnings, and SHALL never
  mutate host state, write to the application database, or shell into
  the guest. The smoke provisioning path SHALL scope its DB-side
  `AppleWorkerProfile` and `AppleVerificationWorkflowRevision` rows to a
  smoke-only marker so it cannot find or approve a production draft
  revision bound to a profile sharing the operator's `--profile` value,
  and SHALL leave the workflow revision in draft state because the
  `agent_iteration` lifecycle gate accepts draft revisions without
  invoking the production approval gate.
  *Tests:* `spec/bin/apple_worker_setup_spec.rb`,
  `spec/services/apple_verification/setup/smoke_attempt_factory_spec.rb`
  *Code:* `bin/apple-worker-setup`,
  `AppleVerification::Setup::SmokeAttemptFactory`
- [x] **APPLE-SETUP-008** — A macOS worker deployment declaration SHALL
  accept only a dedicated service identity, immutable approved image digest,
  credential-free HTTPS guest-executor endpoint, matching GuestProtocol
  version, secret references, managed non-home storage root, positive
  capacity, and the `paid-egress` proxy-only policy; it SHALL reject literal
  tokens, host workspaces or mounts, keychains, clipboard access, arbitrary
  command fields, and unknown configuration fields.
  *Tests:* `spec/services/apple_verification/deployment/declaration_spec.rb`
  *Code:* `AppleVerification::Deployment::Declaration`
- [x] **APPLE-SETUP-009** — When preflight evaluates an authenticated host
  service, it SHALL report guest-executor deployment ready only when the
  service readiness payload agrees with the reviewed declaration's immutable
  image digest, executor version, and GuestProtocol version and is admitting
  work; absent, malformed, mismatched, or draining deployment evidence SHALL
  remain a gap and SHALL not register or enable the worker.
  *Tests:* `spec/services/apple_verification/setup/preflight_spec.rb`
  *Code:* `AppleVerification::Setup::Preflight#check_guest_executor_deployment`
- [x] **APPLE-SETUP-010** — When the setup driver receives a deployment
  declaration path, it SHALL accept only a readable JSON file within the
  checkout whose contents satisfy the deployment declaration contract, pass a
  valid declaration to preflight, and otherwise exit 2 with an operator-facing
  error.
  *Tests:* `spec/bin/apple_worker_setup_spec.rb`
  *Code:* `bin/apple-worker-setup`
