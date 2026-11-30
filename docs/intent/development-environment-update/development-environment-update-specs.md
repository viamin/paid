# EARS Specs: Development Environment Update

> Testable claims for safe automatic development-checkout updates.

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
- [x] **DEVELOPMENT-ENVIRONMENT-UPDATE-004** — Before a full development
  update stops Overmind, readiness metadata SHALL be treated as worker-presence
  evidence and activity-body counts SHALL NOT authorize a stop because a task
  can be reserved before Ruby enters the activity. When both role markers are
  absent, the updater SHALL proceed only after supervisor status and any
  same-workspace orphaned tmux session verify that no `worker_poll` or
  `worker_agent` process will be stopped. Failed or malformed inspection SHALL
  be unknown and SHALL defer before stop. The updater SHALL NOT force-restart
  an owner, reset its attempt, enlarge shutdown/activity deadlines, or change
  control-queue routing.
  *Code:* `bin/dev-update`, `bin/lib/dev_supervisor.sh`.
  *Test:* `spec/lib/dev_update_spec.rb`.
