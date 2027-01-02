# EARS Specs: Development Environment Update

> Testable claims for safe automatic development-checkout updates.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-023** — When the devcontainer starts,
  editor cleanup SHALL inspect both the shared runtime volume and the editor
  owner's `~/.vscode-server`. It SHALL remove only versioned extension downloads and server
  installations older than seven days, retaining the two highest numeric versions
  per extension/platform, two newest servers per architecture, registered versions,
  server links and live process references, including executable and open files.
  Installed extensions SHALL be removed only when explicitly marked obsolete,
  unregistered and older than seven days. Missing or malformed extension metadata
  SHALL preserve installed extensions.
  When a same-UID process has unreadable memory mappings or file descriptors,
  it SHALL skip deletion.
  It SHALL preserve unknown entries, symlinks and user data, refuse redirected
  cleanup roots, serialize execution and default to preview without `--apply`.
  It SHALL skip a candidate if its device, inode or modification time changes
  between inspection and the final removal check.
  Startup SHALL bound cleanup to 15 seconds plus two seconds termination grace
  and continue after a visible failure. Operator age overrides SHALL preserve
  the same version and active-use protections.
  *Code:* `.devcontainer/prune-editor-cache.rb`, `.devcontainer/devcontainer.json`.
  *Tests:* `.devcontainer/test-prune-editor-cache.rb`, `spec/config/devcontainer_file_spec.rb`.

- [ ] **DEVELOPMENT-ENVIRONMENT-UPDATE-015** — When an operator prepares an
  accepted-executor transition, Paid SHALL bind a separate clean worktree in
  the same repository, its exact accepted revision, fresh successful main-push
  CI and system verification in a private owner-only evidence file, private
  target readiness paths and existing
  operating configuration. It SHALL preserve the editing checkout, index,
  untracked work and private snapshots. Missing evidence, unsafe paths,
  configuration conflicts and source drift SHALL defer before worker signals.
  An orphaned primary tmux fallback SHALL require exact user-owned server and
  service-pane identities, no live primary Overmind and no unknown panes; its
  server and descendants SHALL remain bound through absence verification.
  A live primary with a missing socket pathname MAY use its recorded generation
  only after exact controller, primary Procfile, kernel socket ownership and
  tmux-client label checks; its controller and selected service descendants
  SHALL remain bound, while separate SDK or unrelated sessions stay untouched.
  The recorded primary and the separate SDK supervisor SHALL each match their
  complete launch arguments; a changed or additional option SHALL defer as an
  unknown owner before signals.
  An AgentExecutionWorkflow source transition SHALL require bounded successful
  replay of every open execution against target code with a stable execution
  inventory. Unknown changes, replay failures, incomplete histories, unavailable
  observations and exhausted bounds SHALL defer before signals. Qualification
  SHALL NOT schedule activities, reset histories or change workflow state.
  Patch-registry changes outside the AgentExecutionWorkflow section SHALL defer;
  both registry inputs SHALL remain bounded to 64 KiB and bound to the compared
  old and target revisions.
  *Code:* `bin/lib/dev_executor_handoff.rb`, `bin/lib/dev_executor_preflight.rb`,
  `bin/lib/dev_executor_primary.rb`, `bin/lib/dev_executor_supervisor.rb`,
  `bin/lib/dev_executor_probe.rb`, `lib/paid/dev_executor_workflow_replay.rb`.
  *Tests:* `spec/lib/paid/dev_executor_handoff_spec.rb`,
  `spec/lib/paid/dev_executor_supervisor_spec.rb`,
  `spec/lib/paid/dev_executor_preflight_spec.rb`,
  `spec/lib/paid/self_adoption_journal_spec.rb`,
  `spec/lib/paid/dev_executor_workflow_replay_spec.rb`.

- [ ] **DEVELOPMENT-ENVIRONMENT-UPDATE-016** — While an accepted-executor
  transition owns maintenance, ordinary generation updates SHALL defer. Paid
  SHALL reuse the unchanged 120-second exclusive SDK drain, record exact stop
  intent, revalidate the bound source after acknowledgement, retain target
  launch fences and refuse a launch plan while original services remain live.
  The detached bootstrap SHALL use one Procfile flag form and an explicit target
  working root so the private readiness directory cannot become the workspace.
  A rejected pre-stop callback SHALL retain maintenance phase and its exact
  worker snapshots without stop intent. Recovery SHALL retain the target and
  SHALL NOT repeat uncertain signals. The Ruby coordinator SHALL read existing
  protocol 1 journals under the workspace update lock and return a launch
  plan without starting a process. Recovery SHALL NOT issue another plan.
  A stopped protocol 1 launch retry SHALL accept an existing private Procfile
  only if it exactly matches the recorded inputs rendered with the original
  Python quoting or current Ruby quoting.
  Idle preflight SHALL count live GoodJob advisory claims and row claims with
  active or unknown owners. Unclaimed interrupted history and claims owned
  only by natively inactive processes SHALL remain available for recovery
  without counting as executing work. The check SHALL preserve history,
  attempts and scheduling inputs without acquiring job claims.
  *Code:* `bin/lib/dev_executor_handoff.rb`, `bin/lib/dev_executor_launch.rb`,
  `bin/lib/dev_executor_preflight.rb`, `bin/lib/dev_executor_probe.rb`,
  `bin/lib/dev_worker_maintenance.rb`.
  *Tests:* `spec/lib/paid/dev_executor_handoff_spec.rb`, `spec/lib/paid/self_adoption_journal_spec.rb`,
  `spec/lib/paid/dev_executor_preflight_spec.rb`,
  `spec/lib/paid/dev_worker_maintenance_spec.rb`,
  `spec/lib/paid/dev_worker_generations_spec.rb`,
  `spec/lib/paid/dev_executor_job_preflight_spec.rb`.

- [ ] **DEVELOPMENT-ENVIRONMENT-UPDATE-017** — Paid SHALL complete an executor
  transition only after verifying exact new worker boots, clean target source,
  matching executor assertions, unchanged services/profiles/shared capacity,
  loaded GoodJob identity, target-owned web health and a detached healthy
  supervisor. Each Temporal worker SHALL descend from its assigned Overmind
  role and match the PID and start time in that role's readiness record.
  Web identity SHALL use supervisor ancestry, source pins and
  actual listener ownership rather than process-title text. When Ruby erases all
  kernel environment entries while rewriting its title, web source provenance
  SHALL require its exact source-pinned `bin/dev-web` parent, stable owned process
  identities and target working directory. Incorrect or nonempty unpinned
  environments, unrelated launchers and ambiguous health ownership SHALL defer.
  It SHALL retain old retirement evidence before releasing only its target
  fences. Conflicting retirement evidence SHALL leave the fences in place.
  Failed or changed boots SHALL remain incomplete. Recovery from a
  partial release SHALL accept only the recorded target instances. Ordinary
  updates from the retired editing workspace SHALL remain deferred.
  An explicit finish-only preservation signature MAY acknowledge editing changes
  after bootstrap, retaining the original prepared signature. It SHALL match
  current source before and after verification, require unchanged shared
  dependencies and operating configuration, and retain all target and retirement
  guards. Malformed, stale or racing acknowledgements SHALL NOT release fences
  or write a checkpoint. Ordinary finish SHALL continue refusing source drift.
  *Code:* `bin/dev`, `bin/lib/dev_executor_handoff.rb`, `bin/lib/dev_worker_generations.rb`,
  `bin/lib/dev_executor_supervisor.rb`.
  *Tests:* `spec/lib/paid/dev_executor_handoff_spec.rb`, `spec/lib/paid/dev_executor_supervisor_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-001** — When `git stash push
  --include-untracked` fails while `bin/dev-update` handles a dirty working
  tree, the updater SHALL record exactly one `git-stash` failure and stop
  before `git pull`, SHALL leave the working tree and pre-existing stash
  entries untouched, SHALL only set its stash-restoration state after a
  successful stash push, and, when this update already stopped Overmind,
  SHALL attempt a recovery start before exiting. When a successful push
  creates no stash entry (for example, the tree is cleaned concurrently and
  Git reports "No local changes to save"), the updater SHALL leave `refs/stash`
  and any pre-existing `dev-update-autostash` entry untouched and SHALL not
  attempt a restore.
  *Code:* `bin/dev-update`.
  *Test:* `spec/lib/dev_update_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-002** — When a lightweight update's
  trigger context or pull diff includes worker-loaded application code
  (`app/temporal/`, `app/services/`, `app/models/`, `app/jobs/`) or a
  supported runtime dependency (`config/`, `db/migrate/`, `bin/`, `lib/`,
  `Procfile*`, `Gemfile`/lockfiles, `package.json`/lockfiles), the updater
  SHALL dispatch the full graceful restart path exactly once instead of
  claiming Rails will autoload the changes in long-lived workers; when the
  changes are only docs, specs, or web-autoloaded UI/controller code, the
  updater SHALL preserve the lightweight path. The activity that spawns the
  updater SHALL classify the same file sets identically via
  `FULL_RESTART_PATTERNS`.
  *Code:* `bin/dev-update`, `app/temporal/activities/trigger_dev_environment_update_activity.rb`.
  *Test:* `spec/lib/dev_update_spec.rb`, `spec/temporal/activities/trigger_dev_environment_update_activity_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-003** — When a full restart restores an
  Overmind-healthy environment, the updater SHALL verify effective worker
  adoption by waiting, within a bounded poll budget, for the `poll` and
  `agent` Temporal worker readiness files to report the post-update
  `git rev-parse HEAD` revision, and SHALL fail the update loudly when the
  expected checkout revision itself cannot be determined, or when a worker
  is missing, reports an unknown revision, or reports a stale revision; the
  updater SHALL NOT log successful update completion in any of those cases.
  Worker readiness payloads SHALL publish the booted checkout revision
  (development HEAD SHA, or `PAID_DEPLOYED_REVISION` when set) and SHALL NOT
  include secret-bearing process arguments, environment, or credential
  payloads. The verification SHALL use the existing graceful Overmind
  stop/start path and SHALL NOT force-restart active workflow/activity owners,
  widen concurrency or shutdown timeouts, or reset failed runs.
  *Code:* `bin/dev-update`, `lib/paid/worker_readiness.rb`, `bin/temporal_worker`.
  *Test:* `spec/lib/dev_update_spec.rb`, `spec/lib/paid/worker_readiness_spec.rb`.

- [D] **DEVELOPMENT-ENVIRONMENT-UPDATE-004** — Task-safe Temporal worker
  quiescence is deferred to `TEMPORAL-ORCHESTRATION-021`. Activity-body counts
  remain observability only and SHALL NOT be used to authorize a worker stop,
  and missing readiness metadata SHALL NOT be treated as a verified
  no-Temporal-worker state. A failed supervisor inspection SHALL be treated as
  unknown rather than proof that no worker is running.
- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-005** — When a recorder-owned trusted
  measurement consumes Temporal worker readiness, it SHALL consume only the
  durable `poll` and `agent` role observations the worker processes publish
  about themselves and their typed PID, readiness time, raw boot revision,
  boot-time deployment identity, and latest heartbeat fields. It SHALL reject
  other roles and malformed
  identities and SHALL NOT provide a generic host-path reader or process
  argument, environment, credential, or foreign-namespace PID inspection
  capability. A Temporal worker SHALL capture the complete deployment identity
  before Rails loads application code and verify it after routes, activities,
  workflows, and worker registrations are constructed; it SHALL refuse to
  publish readiness or poll when source changed across that startup boundary.
  The real development and production worker entrypoints SHALL capture the
  initial identity before Rails or Active Support is loaded.
  CLI-only `--mode=poll` and `--mode=agent` launches SHALL bind the validated
  mode before readiness resolves its role-specific file; conflicting CLI and
  environment modes SHALL fail before Rails boot.
  *Code:* `app/models/worker_readiness_observation.rb`,
  `lib/paid/worker_readiness/heartbeat.rb`,
  `lib/paid/worker_readiness/startup_identity.rb`,
  `lib/paid/worker_readiness.rb`,
  `bin/temporal_worker`.
  *Test:* `spec/models/worker_readiness_observation_spec.rb`,
  `spec/lib/paid/worker_readiness/heartbeat_spec.rb`,
  `spec/lib/paid/worker_readiness/startup_identity_spec.rb`.

- [ ] **DEVELOPMENT-ENVIRONMENT-UPDATE-006** — Before stopping a supported
  Temporal worker cohort, the standalone updater SHALL resolve the actual
  supervisor descendants' PID/start-time, workspace and launch mode, reject
  uncovered or changing workers, and obtain complete two-stage public-SDK
  quiescence for both roles within the configured finite drain budget. Normal
  drains SHALL default to 45 minutes and accept at most one hour; invalid
  budgets SHALL fail before discovery or admission requests. Timeout SHALL
  preserve active work and release only the controller's unacknowledged
  requests. Stop/start and retirement bounds SHALL remain separate. It SHALL retain
  the controller's exclusive locks through stop, setup and target boot
  verification, bind an effective mode before readiness publication, coalesce
  both-mode roles through the canonical
  `paid-worker-ready-temporal_worker-both` marker without double-locking,
  treat an old unsuffixed `paid-worker-ready-temporal_worker` marker as
  legacy evidence that defers admission,
  fence every supported target marker path, and prevent
  controller lock/control-pipe descriptors from reaching restarted services.
  It SHALL reopen only its owned generation after proving target boots and
  every original process instance has exited. Interrupted acknowledged updates
  SHALL remain closed with actionable phase-aware recovery for unchanged,
  known mixed, stopped and verified target cohorts; unknown visibility SHALL
  NOT authorize stop or reopening. Pre-stop abort SHALL reopen only unchanged
  workers, and unsupported legacy workers SHALL defer automatically without
  cancelling owners or changing queues, task attempts, deadlines, concurrency
  or shutdown budgets. Process discovery SHALL emit only role PID/start-time
  identities, never raw process arguments, environment or credentials.
  Explicit retirement of a historical acknowledged/stopped generation SHALL
  preserve its original journal, require serialized ownership, prove every
  original PID/start-time instance absent, verify a stable supervisor-identified
  current cohort for both roles and require all recorded request paths absent.
  Live or unknown originals, request ownership, cohort races, malformed metadata
  and unknown visibility SHALL defer without changing workers or admission.
  Retirement SHALL NOT acknowledge current quiescence or authorize stop/resume;
  a new drain SHALL independently satisfy the existing acknowledgement contract.
  *Required tests:* `spec/lib/dev_update_spec.rb`,
  `spec/lib/paid/worker_admission_consumer_spec.rb`,
  `spec/lib/paid/worker_admission_cohort_spec.rb`, the protocol's supplier and
  controller tests, and real unchanged-budget SDK/server adoption evidence.
  *Retirement tests:* `spec/lib/paid/worker_admission_retirement_spec.rb`.

- [ ] **DEVELOPMENT-ENVIRONMENT-UPDATE-018** — When the owner has accepted
  and deliberately activated the deferred-adoption policy after its bootstrap
  prerequisite, a self-repository source merge whose independent source,
  security, review, CI, migration, scope, and acceptance gates passed SHALL
  durably record its merged revision, changed paths, pull-request lineage and
  source-acceptance evidence, and SHALL NOT start checkout update, dependency
  preparation, migration, image switch, worker stop, or worker adoption.
  Repeated merge observations SHALL preserve prior source evidence and failures
  while coalescing only the newest compatible target. Before that prerequisite
  is verified, the policy SHALL remain disabled and SHALL NOT claim source
  integration is operating adoption.
  *Planned code:* deferred-adoption request recorder and merge trigger.
  *Planned test:* persistent activity/service specification.

- [ ] **DEVELOPMENT-ENVIRONMENT-UPDATE-019** — When an operator resumes a
  deferred adoption after the supported #5293/#5326 quiescence capability is
  available, reconciliation SHALL recheck the exact target, source scope,
  checkout/dependency/schema compatibility, worker identity and drain
  readiness before any operating action. It SHALL expose source merged,
  target prepared, draining, adoption deferred, restart failed and worker
  adopted with expected and running revisions, bounded active counts, elapsed
  time and a release condition. Unknown or mixed compatibility, active or
  ambiguous ownership, timeout, crash, retry exhaustion, or restart failure
  SHALL remain visible and deferred; repeated reconciliation SHALL be
  idempotent and SHALL NOT force-restart owners, reopen a live drain, or alter
  existing attempts, deadlines, queues, concurrency, or shutdown budgets.
  *Planned code:* reconciliation service and operator projection.
  *Planned test:* service and devcontainer acceptance evidence.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-009** — When Overmind status includes its
  Ruby wrapper's single absolute tmux-path preamble, supervisor validation and
  worker discovery SHALL accept the following strict status table. Unknown or
  repeated preambles, malformed rows and unverified worker identities SHALL
  remain unavailable. Discovery failure SHALL retain its diagnostic without
  asserting that the worker lacks admission capability.
  *Code:* `bin/lib/worker_admission_cohort.rb`, `bin/lib/dev_supervisor.sh`,
  `bin/lib/dev_worker_admission.sh`, `bin/dev-update`.
  *Tests:* `spec/lib/paid/worker_admission_cohort_spec.rb`,
  `spec/lib/paid/dev_supervisor_status_spec.rb`, `spec/lib/dev_update_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-027** — When the supported Overmind
  installation provides a RubyGems-generated launcher on PATH, the normal
  supervisor invocation SHALL resolve the native CLI payload that launcher
  wraps and invoke it directly with the launcher's PATH (the gem's prebuilt
  tmux directory first when the gem ships one), so status output's first
  line is the strict PROCESS/PID/STATUS table header. Argument passing, the
  `OVERMIND_SOCKET` Unix control binding, exit status and error output SHALL
  be preserved for start/status/stop/restart/quit. A command that is not the
  generated overmind launcher, or a gem whose payload cannot be resolved,
  SHALL keep the existing PATH invocation. No general stdout filtering or
  host command/path selection SHALL be introduced, and unknown status output
  SHALL remain unavailable.
  *Code:* `bin/lib/dev_supervisor.sh`, `bin/dev`, `bin/dev-update`,
  `bin/lib/dev_worker_admission.sh`.
  *Tests:* `spec/lib/paid/dev_supervisor_overmind_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-007** — When a successful pull brings
  migration files into the live checkout, the updater SHALL apply migrations
  before post-pull worker admission can defer either a full update or a
  lightweight update promoted to full. It SHALL run migrations once per
  invocation with automatic schema dumping disabled, preserve worker stop
  authorization, and report migration failure before attempting restart.
  Successful migration with deferred worker admission SHALL NOT be reported
  as successful worker adoption or update completion. The updater SHALL NOT
  prune orphan databases.
  *Code:* `bin/dev-update`.
  *Test:* `spec/lib/dev_update_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-008** — When an update has compatible
  cumulative source changes and supported workers, `bin/dev-update` SHALL
  prepare and verify a separately supervised immutable standby generation,
  reuse the shared-budget rolling admission protocol, admit new tasks before
  old admitted work finishes, and retire only verified quiescent instances.
  Pending handoffs SHALL preserve both generations and resume the pinned target
  before another update. The primary checkout SHALL remain unchanged until
  retirement. Web and GoodJob SHALL update separately without stopping the
  Temporal generation supervisor. Automatic updates SHALL use this same path.
  Startup failure, malformed state, incompatible changes and unknown process
  identities SHALL NOT authorize a whole-supervisor fallback after managed
  generation ownership exists. When the devcontainer starts with a managed
  generation or executor transition marker, its post-start hook SHALL
  provision Docker dependencies and skip ordinary application setup. An active
  generation with verified prior-container readiness, absent owners and stale
  supervisor sockets SHALL restart its pinned source and verify fresh Temporal
  and GoodJob readiness. Before reporting startup success, cold recovery and
  same-boot re-runs SHALL require a bounded supervisor-owned web health check:
  the primary checkout's web descendant that owns the IPv4 loopback listener
  SHALL answer `/up` and serve non-empty compiled CSS and JavaScript responses
  with 200. The probe SHALL use the primary asset pipeline's resolved URLs
  and verify the served content against the corresponding compiled builds.
  Before cold launch, startup SHALL complete both JavaScript and CSS
  builds through the primary checkout's Yarn resolution path. The worker
  supervisor SHALL run from the recorded immutable source while the primary
  supervisor SHALL run from the primary checkout advanced by later updates.
  Live owners SHALL be preserved; partial or unknown
  state SHALL fail visibly without starting duplicate services. Cold startup
  SHALL retain previous readiness through launch failure and require replacement
  boot identities with the same operating service identity before success.
  Supervisor status SHALL be parsed with the shared bounded admission parser;
  dead retired Temporal rows in the primary supervisor SHALL NOT conceal dead
  active services. Updater discovery SHALL recognize the recorded operating
  source under its existing user and socket identity checks.
  Explicit drained maintenance SHALL verify SDK
  quiescence and original-process exit before ordinary setup, and SHALL
  preserve migration ordering, recovery and instance-bound stop intent.
  When an active local snapshot needs a dependency update, explicit drained
  maintenance SHALL require clean integrated main, installed locked dependencies
  and a controllable primary web service. It SHALL recheck them before stop,
  leave replacements fenced until the original instances exit and verify the
  original source's acknowledgement. It SHALL finish GoodJob and web adoption
  through the main path. Workflow and runtime configuration changes
  SHALL defer this transition.
  When clean managed main advances with new Rails migrations and no other
  incompatible changes, automatic updates SHALL pin the target and drain
  the serving cohort, including a local snapshot. Paid SHALL verify original
  process exit, stop web and GoodJob, fast-forward to that target and run
  migrations with schema dumping disabled before starting the replacement.
  It SHALL keep admission closed until GoodJob and web have adopted the target.
  A failed migration SHALL retain the stopped state for recovery without
  launching replacements. Recovery SHALL preserve the target and skip
  completed migration steps. Modified historical migrations, unrelated
  database files and mixed incompatible changes SHALL defer.
  For a managed main update, one new reversible column-comment migration
  with a matching comment-only schema diff SHALL use the rolling path.
  Paid SHALL inspect the committed migration without executing it, apply only
  that version from the immutable target with schema dumping disabled and
  preserve the primary checkout until retirement. Extra statements, structural
  changes, other migrations or an unmatched diff SHALL NOT use this rolling
  exception.
  Rollback SHALL retain the existing handoff's admission and retirement checks.
  *Code:* `bin/dev-update`, `bin/lib/dev_worker_generations.rb`, `bin/dev`,
  `bin/lib/dev_worker_supervisor.rb`, `bin/lib/dev_worker_capacity.rb`,
  `bin/lib/dev_worker_launch.rb`,
  `bin/lib/dev_worker_comment_migration.rb`,
  `bin/lib/dev_worker_adoption.rb`,
  `bin/lib/dev_worker_maintenance.rb`,
  `app/temporal/activities/trigger_dev_environment_update_activity.rb`,
  `.devcontainer/start-application.sh`.
  *Test:* `spec/config/devcontainer_file_spec.rb`, `spec/lib/dev_update_spec.rb`,
  `spec/lib/paid/dev_worker_supervisor_spec.rb`, `spec/lib/paid/dev_worker_capacity_spec.rb`,
  `spec/lib/paid/dev_worker_launch_spec.rb`,
  `spec/lib/paid/dev_worker_adoption_spec.rb`,
  `spec/lib/paid/dev_worker_maintenance_spec.rb`,
  `spec/lib/paid/dev_worker_generations_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-010** — When a local worker snapshot is
  requested, Paid SHALL commit the effective source only in a private local
  branch/worktree using normal hooks, preserving primary HEAD, index and edits.
  Unsafe paths, unresolved conflicts, excessive inputs, hook failures or source
  races SHALL defer before admission. Failed unadmitted captures SHALL remove
  their private worktree and branch; recovery SHALL retain admitted commits.
  Untracked `.devcontainer` and `db/` source SHALL retain the same path, secret, byte and
  symlink checks as other source directories. The primary-only
  `in_progress_sessions.md` note SHALL remain outside the captured source while
  its edits remain part of the preservation signature.
  *Code:* `bin/lib/dev_worker_snapshot.rb`.
  *Tests:* `spec/lib/paid/dev_worker_snapshot_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-011** — When converting a mutable primary
  cohort to an immutable local snapshot, Paid SHALL verify standby identity,
  services and shared budgets before draining, retire originals only after SDK
  acknowledgement, and open replacement admission only after exact original
  process absence. Verified orphan conversion SHALL require a stale socket, no
  live primary supervisor, unchanged wrapper source and both exact pane chains
  under one owned tmux server. Launch/stop/release recovery SHALL preserve ownership and
  SHALL NOT repeat uncertain signals or restart other services.
  *Code:* `bin/lib/dev_worker_supervisor.rb`, `bin/lib/dev_worker_generation_snapshot.rb`,
  `bin/lib/dev_worker_generations.rb`.
  *Tests:* `spec/lib/paid/dev_worker_generation_snapshot_spec.rb`,
  `spec/lib/paid/dev_worker_supervisor_spec.rb`,
  `spec/lib/paid/dev_worker_generations_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-012** — When immutable local snapshots
  already own workers, compatible local snapshots SHALL reuse rolling handoff
  and rollback without changing the primary checkout or web service; GoodJob
  SHALL adopt the same committed source through
  DEVELOPMENT-ENVIRONMENT-UPDATE-021.
  Incompatible changes and uncaptured upstream updates SHALL defer explicitly;
  local snapshot operations SHALL NOT invoke setup or database pruning.
  *Code:* `bin/lib/dev_worker_generation_snapshot.rb`, `bin/lib/dev_worker_generations.rb`.
  *Tests:* `spec/lib/paid/dev_worker_generation_snapshot_spec.rb`, `spec/lib/paid/dev_worker_generations_spec.rb`,
  `spec/lib/dev_update_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-013** — When development updates run setup,
  migrations, restart or recovery, the updater SHALL preserve orphaned worktree
  databases and SHALL NOT invoke destructive database pruning. The standalone
  pruning tool SHALL remain available for an operator dry run and separately
  authorized cleanup.
  *Code:* `bin/dev-update`.
  *Test:* `spec/lib/dev_update_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-014** — Before starting either role in a
  worker snapshot, Paid SHALL link the existing nonempty primary development
  fallback signing file into the ignored snapshot configuration. The replacement
  worker SHALL resolve the same signing key as the primary application: the
  worker environment SHALL mirror the running primary supervisor's signing
  variables. During initial orphan conversion, Paid SHALL verify the
  recorded original workers against live readiness and the orphan retirement
  checks. The owned tmux server, both workers and its primary web listener
  SHALL agree on all signing variables, including absence. For later rolling
  updates with the same orphaned primary, Paid SHALL verify the previous
  generation's live worker identities and source, require the same agreement,
  and retain the previous signing digest as a launch prerequisite. The web
  listener SHALL belong to the owned web pane and its `bin/dev-web` launcher.
  When Puma has erased the environment, Paid SHALL require the verified Ruby
  listener's launcher to agree with the tmux server and both workers.
  Ambiguous signing variables SHALL defer. An unobservable
  or inconsistent primary supervisor environment SHALL defer before
  sharing configuration and again before launch. No dotenv file SHALL contribute
  a key, and a differing resolved key
  digest SHALL defer. Explicit environment or encrypted-credential signing
  configuration SHALL remain supported without generating a fallback.
  Symlinked primary fallback files or primary temporary directories SHALL defer.
  Empty/unavailable fallback files, conflicting snapshot files and external
  temporary-directory links SHALL defer before launch, and the shared link
  SHALL be re-verified immediately before the launch so a worker boot cannot
  regenerate the primary's key. The verified digest SHALL be retained in the
  generation state; re-resolving either workspace's key immediately before launch
  SHALL match it, including explicit and encrypted-credential configuration.
  Changed signing inputs SHALL defer. Recovery SHALL NOT rewrite signing configuration
  in a started generation. Secret values SHALL NOT enter Git, launch arguments
  or diagnostics.
  *Code:* `bin/lib/dev_worker_launch.rb`, `bin/lib/dev_worker_signing.rb`, `bin/lib/dev_worker_supervisor.rb`.
  *Test:* `spec/lib/paid/dev_worker_launch_spec.rb`, `spec/lib/paid/dev_worker_signing_spec.rb`,
  `spec/lib/paid/dev_worker_supervisor_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-020** — When an explicit committed local
  worker revision is requested, Paid SHALL require a full commit SHA descending
  from every active immutable local worker revision and from the current primary
  HEAD, then retain cumulative compatibility, readiness, shared-budget,
  admission, retirement and rollback checks. Bootstrap, unpinned inputs and
  drained maintenance SHALL defer. The primary HEAD, index, pending edits and
  other services SHALL remain unchanged; GoodJob adoption SHALL follow
  DEVELOPMENT-ENVIRONMENT-UPDATE-021. Checkout mutation or source races SHALL
  defer before admission. Pending handoffs SHALL retain their existing pinned
  target. Receipts SHALL identify excluded primary changes and SHALL NOT
  authorize an adoption claim for the whole dirty primary source. Ordinary
  full-workspace snapshots SHALL retain their existing contract.
  *Code:* `bin/dev-update`, `bin/lib/dev_worker_snapshot.rb`,
  `bin/lib/dev_worker_generation_snapshot.rb`, `bin/lib/dev_worker_generations.rb`.
  *Tests:* `spec/lib/paid/dev_worker_snapshot_spec.rb`,
  `spec/lib/paid/dev_worker_generation_snapshot_spec.rb`,
  `spec/lib/paid/dev_worker_generations_spec.rb`, `spec/lib/dev_update_spec.rb`.

- [ ] **DEVELOPMENT-ENVIRONMENT-UPDATE-021** — When an adopted or active committed
  development worker generation changes, the dedicated GoodJob worker SHALL
  validate its clean pinned source and a non-fetching preflight with matching
  database identity and queue/thread configuration before stopping admission.
  It SHALL use nonblocking public capsule shutdown, preserve all admitted jobs
  until complete shutdown acknowledgement, revalidate source, and replace its
  process image without overlapping fetching workers or signal watchdogs.
  The preflight and replacement child environments SHALL clear inherited
  Bundler gemfile and lockfile selections so the child pairs the target Gemfile
  with the lockfile beside it, including when the parent pins different locked
  dependencies, without altering either checkout or the parent environment.
  Startup SHALL verify source identity across Rails boot and preserve preflight
  database and queue/thread identity before fetching. The updater SHALL verify
  fresh, process-bound target GoodJob readiness before updating primary source
  or declaring adoption complete. Timeout, legacy workers, malformed state,
  stale identity and failed preflight SHALL remain pending without stopping
  owners, altering jobs or increasing limits. Recovery SHALL observe the same
  recorded target and drain rather than create another worker.
  *Code:* `bin/jobs`, `lib/paid/good_job_worker/source_adoption.rb`,
  `bin/lib/dev_worker_adoption.rb`, `bin/lib/dev_worker_generations.rb`.
  *Tests:* `spec/lib/paid/good_job_worker/source_adoption_spec.rb`,
  `spec/lib/paid/dev_worker_adoption_spec.rb`,
  `spec/lib/paid/dev_worker_generations_spec.rb`.

Tracking for DEVELOPMENT-ENVIRONMENT-UPDATE-021: [#6101](https://github.com/viamin/paid/issues/6101).

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-022** — When review dependency prewarming
  runs, it SHALL resolve a verified current default-branch revision and use the
  shared review preparation admission path. Unknown branch identity SHALL fail
  visibly without requesting work for an old build revision. Prewarming SHALL
  NOT block reviewer execution or development-update completion, imply verified
  review readiness, or re-enable a disabled automatic prepared-image flag.
  *Tests:* `spec/services/review_dependency_images/prewarm_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-024** — When an automatic upstream update
  runs on clean managed main, Paid SHALL use the rolling main path even when
  workers run a local snapshot. It SHALL verify the primary web supervisor
  before leaving a local snapshot, adopt the exact upstream commit even for
  identical trees, and restore snapshot identity on rollback. Incompatible
  changes SHALL defer before launch unless the managed migration rules in
  DEVELOPMENT-ENVIRONMENT-UPDATE-008 apply. Dependency-only exceptions for an active
  local snapshot SHALL require already integrated main and the exclusive
  preflight and drain in DEVELOPMENT-ENVIRONMENT-UPDATE-008. Automatic
  updates SHALL NOT install dependencies. When the repository-local
  `paid.autoLocalSnapshots` setting is true, automatic updates on dirty main
  SHALL use the existing snapshot controller, preserving upstream
  integration requirements, executor pins, compatibility checks, pending-target
  ownership, safe admission, retirement, readiness and primary source. Missing
  or false settings SHALL NOT authorize automatic local capture; explicit
  snapshot and recovery operations SHALL remain available. Non-development
  environments SHALL NOT automatically adopt local snapshots. An active target
  with incomplete GoodJob adoption SHALL finish that adoption before a new
  capture; a different pinned revision SHALL remain deferred rather than claim
  success for the existing target.
  *Code:* `bin/lib/dev_worker_generation_snapshot.rb`, `bin/lib/dev_worker_generations.rb`, `bin/lib/dev_local_updates.rb`.
  *Tests:* `spec/lib/paid/dev_worker_generations_spec.rb`,
  `spec/lib/paid/dev_local_updates_spec.rb`.

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-025** — While automatic local adoption is
  enabled in development on main, one workspace watcher SHALL coalesce source
  changes for ten seconds before invoking the existing snapshot updater.
  For an active local snapshot on clean main matching origin/main, the
  watcher SHALL use the integrated main path without fetching. It
  SHALL preserve edits arriving during a handoff, suppress successful unchanged
  inputs across restarts, retry deferred inputs no more than every five minutes,
  and resume pending updates no more than every thirty seconds. Disabling or
  stopping the watcher SHALL NOT cancel an admitted update. Operational status
  SHALL distinguish disabled, waiting, adopting, pending, deferred and verified;
  malformed input and unsupported maintenance SHALL remain visible and deferred.
  Verified status and unchanged-input suppression SHALL bind to the active
  controller journal's full-workspace snapshot signature and revision, never
  an attempted signature or updater exit alone. For a managed main update,
  the watcher SHALL verify the clean primary and immutable source at the
  exact adopted revision with completed GoodJob adoption before suppressing
  another capture. A rollback, missing evidence
  or partial pinned snapshot SHALL invalidate cached full-workspace adoption.
  Status SHALL expose watcher liveness, and disabling SHALL remain available
  when observation metadata is malformed.
  *Code:* `bin/dev-local-updates`, `bin/lib/dev_local_updates.rb`, `Procfile.dev`.
  *Tests:* `spec/lib/paid/dev_local_updates_spec.rb`.

Tracking: [#6353](https://github.com/viamin/paid/issues/6353).

- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-026** — When an operator needs a finite
  GoodJob producer drain for an accepted-executor transition, the supported
  producer window SHALL capture the exact per-key cron enabled baseline and
  explicit enabled-array membership and a non-secret GoodJob database identity
  through a read-only development probe, pause exactly the currently enabled
  cron entries except an operator-retained critical set through the public
  `CronEntry` API, and record the baseline, owned keys and a fixed restoration
  deadline and detached-controller identity in a private owner-only journal. Pausing SHALL rely on GoodJob's
  per-key override arrays, which are consulted on every firing independently
  of the queue-pause setting; a default-disabled entry SHALL be paused only
  through its enabled-array membership. A dedicated detached controller SHALL
  restore the exact owned baseline no later than the recorded deadline, and
  owned release SHALL restore it immediately; unrelated array members SHALL
  remain untouched, a completed restoration SHALL be a no-op, and any later
  invocation SHALL restore an expired unrestored window before new actions; a
  missing or replaced controller SHALL be reported as controller-lost rather
  than as an active bounded window.
  A concurrent active window, a foreign or malformed journal, a
  non-development environment, or failed probe evidence SHALL defer before any
  entry changes. Pause and restoration SHALL verify the captured database identity
  in the mutating transaction and its completion receipt; a mismatch SHALL leave
  the journal incomplete and entries untouched. Every admitted inventory SHALL
  support release and deadline restoration without command-line argument limits.
  The window SHALL NOT force-complete jobs, remove containers,
  signal workers, pause retained entries, or extend its recorded deadline, and
  the executor coordinator SHALL neither open nor restore it.
  *Code:* `bin/dev-producer-window`, `bin/lib/dev_producer_window.rb`.
  *Tests:* `spec/lib/paid/dev_producer_window_spec.rb`,
  `spec/models/good_job/cron_entry_producer_window_spec.rb`.

Tracking: [#6074](https://github.com/viamin/paid/issues/6074).
