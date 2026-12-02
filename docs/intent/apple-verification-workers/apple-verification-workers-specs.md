# EARS Specs: Apple Verification Workers

- [x] **APPLE-WORKER-001** — When a verification request names capabilities or
  platform constraints unsupported by its immutable profile, the system SHALL
  reject it before provisioning and SHALL use provider-neutral capability names.
- [x] **APPLE-WORKER-002** — Input and output manifests SHALL use RDR-057
  transfer lanes with allowlisted fields and SHALL reject host paths, provider
  lifecycle fields, and raw or secret-shaped credential values.
- [x] **APPLE-WORKER-003** — Each project SHALL persist exactly one Apple
  verification mode of `off`, `on_demand`, or `automatic`.
- [x] **APPLE-WORKER-004** — Workflow revisions SHALL have `draft`, `approved`,
  `superseded`, or `disabled` state; only a project administrator MAY approve a
  revision with an active profile, and approval SHALL bind committed content,
  verification files, profile, gate, and required/advisory checks immutably. At
  most one revision per project SHALL be approved at a time.
- [x] **APPLE-WORKER-005** — Each attempt SHALL bind account, project, source,
  workflow, profile, and gate; its profile and gate SHALL match its workflow;
  it SHALL use an explicit lifecycle state; and a draft workflow MAY run only
  at the advisory `agent_iteration` gate, while enforcement gates require an
  approved workflow. An attempt SHALL reject a revoked profile.
- [x] **APPLE-WORKER-006** — A waiver SHALL apply to exactly one attempt and
  SHALL bind its project-administrator actor, reason, expiry, source, workflow,
  gate, and checks.
- [x] **APPLE-WORKER-007** — Audit events and resource-ledger entries linked to
  an Apple attempt SHALL have matching account/project ownership; external VMs
  SHALL use the ledger's `verification_vm` resource kind.
- [x] **APPLE-WORKER-008** — When a caller invokes the macOS host lifecycle API,
  the system SHALL authenticate a versioned request and accept only readiness,
  clone, start, inspect, stop, destroy, and Paid-owned inventory operations.
  *Tests:* `spec/services/apple_verification/host_service_spec.rb`
  *Code:* `AppleVerification::HostService`
- [x] **APPLE-WORKER-009** — If a host lifecycle request contains executable
  text, repository or host paths, mounts, or an image outside the configured
  immutable-image allowlist, the system SHALL reject it before provider work.
  *Tests:* `spec/services/apple_verification/host_service_spec.rb`
  *Code:* `AppleVerification::HostService`
- [x] **APPLE-WORKER-010** — When an Apple VM is provisioned, stopped,
  destroyed, or reconciled, the system SHALL use provider-neutral handles,
  persist Paid ownership metadata in the provisioning and external-resource
  ledgers, register a configured cleanup and inventory adapter before recording
  the provisioning intent, make lifecycle retries idempotent by request ID
  within the resource ownership scope by retrying a failed start from its
  recorded VM while retaining a retryable provisioning ledger state, and retain
  created resources for reconciliation until cleanup succeeds.
  *Tests:* `spec/services/apple_verification/tart_provider_spec.rb`,
  `spec/services/apple_verification/lifecycle_spec.rb`
  *Code:* `AppleVerification::TartProvider`, `AppleVerification::Lifecycle`,
  `AppleVerification::TartRunner`, `ExecutionRunners::ResourceReconciler`
- [x] **APPLE-WORKER-011** — When Paid parses `.paid/apple-verification.yml`,
  the system SHALL accept only typed fields describing Xcode projects or
  workspaces, shared schemes, application bundle identifiers, test plans, Swift
  Package Manager dependency resolution, iOS/iPadOS Simulator destinations,
  and native macOS profiles; capture profiles SHALL declare a bundle identifier
  and iOS/iPadOS capture profiles SHALL declare a Simulator destination,
  and SHALL reject an unknown declarative flow operation or an unsupported
  dependency bootstrap system with a deterministic diagnostic before any
  worker is provisioned.
  *Tests:* `spec/services/apple_verification/configuration_parser_spec.rb`
  *Code:* `AppleVerification::ConfigurationParser`, `AppleVerification::Configuration`
- [x] **APPLE-WORKER-012** — When Paid infers a starting configuration from
  repository contents, it SHALL derive candidate profiles only from detected
  Xcode projects/workspaces, shared schemes, test plans, and Swift Package
  Manager manifests, and the inferred configuration SHALL remain advisory
  until a user confirms it.
  *Tests:* `spec/services/apple_verification/infer_configuration_spec.rb`
  *Code:* `AppleVerification::InferConfiguration`
- [x] **APPLE-WORKER-013** — When repository configuration is synced for a
  project, the system SHALL bind a draft workflow revision to the exact file
  content digest, an active worker profile compatible with every declared
  platform, Xcode version constraint, and simulator constraint, and
  required/advisory checks derived from the configuration, retain that exact
  configuration content for digest-bound guest operation derivation, carrying
  each declared Xcode project or workspace into its build and test operations
  and optional test plan into its test operation, and SHALL never
  mutate an approved revision's binding.
  *Tests:* `spec/services/apple_verification_workflow_revisions/sync_from_configuration_spec.rb`, `spec/services/apple_verification/guest_manifest/build_spec.rb`,
  `spec/services/apple_verification_workers/version_requirement_spec.rb`
  *Code:* `AppleVerificationWorkflowRevisions::SyncFromConfiguration`,
  `AppleVerificationWorkers::VersionRequirement`,
  `AppleVerification::GuestManifest::Build`

- [x] **APPLE-WORKER-014** — When a repository configuration declares
  `bootstrap: xcodegen`, workflow sync and attempt validation SHALL select or
  accept only an active immutable worker profile advertising the `xcodegen`
  capability and referencing an image with a pinned XcodeGen version; a missing
  capability SHALL fail explicitly as unsupported before guest provisioning.
  *Tests:* `spec/services/apple_verification_workflow_revisions/sync_from_configuration_spec.rb`,
  `spec/services/apple_verification_attempts/validate_spec.rb`,
  `spec/models/apple_verification_workers_spec.rb`.
  *Code:* `AppleVerification::Configuration`,
  `AppleVerificationWorkflowRevisions::SyncFromConfiguration`,
  `AppleVerificationAttempts::Validate`, `AppleWorkerProfile`.
