# EARS Specs: Toolchain Pin Management

> Testable claims for how `bin/update` keeps pinned third-party tool versions
> current and consistent. Status markers: `[x]` implemented · `[ ]` active gap ·
> `[D]` deferred. Each ID is a grep target across specs, tests, and code
> (`grep -r TOOLCHAIN-PIN-001`).

## Pin Registry

- [x] **TOOLCHAIN-PIN-001** — The toolchain pin registry SHALL declare, for
  every Paid-owned pin, each file that carries it and the pattern that locates
  it, so that pin locations are defined in one place rather than rediscovered
  by each caller.
  *Tests:* `spec/config/toolchain_pins_spec.rb`.
  *Code:* `scripts/lib/toolchain_pins.rb`.

- [x] **TOOLCHAIN-PIN-002** — When a registry pattern fails to match the file
  it is declared against, the update SHALL hold the whole group, surface the
  drift as a warning at the end of the run, and continue with other groups, so
  a reworded file cannot silently disable its own update path and one stale
  entry cannot stop every other pin from being checked.
  *Tests:* `spec/config/toolchain_pins_spec.rb`.
  *Code:* `scripts/lib/toolchain_pins.rb`, `bin/update`.

- [x] **TOOLCHAIN-PIN-003** — Every version a registry entry currently records
  SHALL be identical across all files in that entry's consistency group, and
  across every declaration one file makes, so environments never diverge on a
  pin.
  *Tests:* `spec/config/toolchain_pins_spec.rb`.
  *Code:* `scripts/lib/toolchain_pins.rb`.

- [x] **TOOLCHAIN-PIN-004** — When PR verification checks Ruby lockfile
  metadata, it SHALL require `BUNDLED WITH`, reject a differing Bundler checksum
  version when present, and accept an absent optional checksum entry without
  failing before that case is evaluated.
  *Tests:* `spec/config/pr_artifact_workflow_spec.rb`.
  *Code:* `.github/workflows/pr-artifact-check.yml`.

## Paid-Owned Binary Pins

- [x] **TOOLCHAIN-PIN-010** — When `bin/update` runs, it SHALL resolve the
  latest upstream release of each Paid-owned binary pin (`yarn`, `ast-grep`,
  `scc`, `rathole`, `rtk`, `codegraph`) and rewrite every file in that pin's
  consistency group.
  *Tests:* `spec/config/toolchain_pins_spec.rb`.
  *Code:* `bin/update`, `scripts/lib/toolchain_pins.rb`.

- [x] **TOOLCHAIN-PIN-011** — When a binary pin's install path verifies a
  SHA-256 checksum, `bin/update` SHALL rewrite the per-architecture checksums
  from the same upstream release that supplied the version, resolving a
  checksum the release does not publish by hashing the asset, and SHALL refuse
  any checksum that is not a SHA-256 digest.
  *Tests:* `spec/lib/upstream_registries_spec.rb`.
  *Code:* `scripts/lib/upstream_registries.rb`, `bin/update`.

- [x] **TOOLCHAIN-PIN-012** — `package.json` SHALL declare the Tailwind build
  tool through `@tailwindcss/cli` and SHALL NOT also pin a redundant direct
  `tailwindcss` dependency, because the CLI already carries the runtime the
  build entry point needs.
  *Tests:* `spec/config/toolchain_pins_spec.rb`.
  *Code:* `package.json`.

## PostgreSQL Pins

- [x] **TOOLCHAIN-PIN-020** — When a newer PostgreSQL patch release exists
  within the pinned major version, `bin/update` SHALL update the server image
  pin in every Compose file and workflow service block that carries it,
  preserving each image reference's registry prefix.
  *Tests:* `spec/config/toolchain_pins_spec.rb`,
  `spec/lib/upstream_registries_spec.rb`.
  *Code:* `bin/update`, `scripts/lib/toolchain_pins.rb`.

- [x] **TOOLCHAIN-PIN-021** — When `bin/update` updates the PostgreSQL server
  image pin, it SHALL resolve each image's client package version from the PGDG
  package index for that image's target distribution rather than constructing
  it, because the PGDG package revision is not derivable from the upstream
  version.
  *Tests:* `spec/lib/upstream_registries_spec.rb`.
  *Code:* `scripts/lib/upstream_registries.rb`, `bin/update`.

- [x] **TOOLCHAIN-PIN-022** — When a resolved PostgreSQL client package does
  not exist, for every architecture Paid builds, in the PGDG index of every
  target distribution, `bin/update` SHALL leave the whole PostgreSQL group
  unchanged, so an image is never pinned to a package that cannot be installed.
  *Tests:* `spec/lib/upstream_registries_spec.rb`.
  *Code:* `scripts/lib/upstream_registries.rb`, `bin/update`.

- [x] **TOOLCHAIN-PIN-023** — When a PostgreSQL major version newer than the
  pinned major is available, `bin/update` SHALL report it and SHALL NOT apply
  it, because a major upgrade requires a data migration.
  *Tests:* `spec/lib/upstream_registries_spec.rb`.
  *Code:* `bin/update`, `scripts/lib/upstream_registries.rb`.

- [x] **TOOLCHAIN-PIN-024** — CI SHALL verify that each image's pinned
  PostgreSQL client package matches the pinned server version and that image's
  target distribution, without assuming a fixed PGDG package revision, and
  SHALL verify that every workflow service block that declares the pinned
  server names the pinned version.
  *Tests:* `spec/config/ci_workflow_file_spec.rb`.
  *Code:* `.github/workflows/ci.yml`.

- [x] **TOOLCHAIN-PIN-025** — When `bin/update` updates the PostgreSQL server
  image pin, it SHALL also update the Paid-owned seeded PostgreSQL
  service-container default through the same PostgreSQL consistency group. A
  migration SHALL update only an allowlist that exactly equals the prior full
  default; it SHALL preserve customized allowlists and all persisted service
  containers.
  *Tests:* `spec/config/toolchain_pins_spec.rb`,
  `spec/migrations/reconcile_postgresql_service_container_default_spec.rb`.
  *Code:* `scripts/lib/toolchain_pins.rb`, `db/seeds/service_containers.rb`,
  `ReconcilePostgresqlServiceContainerDefault` migration.

- [x] **TOOLCHAIN-PIN-026** — When a running service container reports an
  image reference different from its persisted requested image, or a running
  PostgreSQL service still requests an older Paid default, the service
  reconciliation job SHALL emit an actionable structured warning containing
  both references and SHALL leave the container and its data intact.
  *Tests:* `spec/jobs/service_container_reconciliation_job_spec.rb`.
  *Code:* `ServiceContainerReconciliationJob`.

- [x] **TOOLCHAIN-PIN-027** — When the screenshot seed data re-runs against a
  dataset seeded before a PostgreSQL default pin change, it SHALL converge its
  seed-owned PostgreSQL service container to the image the same run writes into
  the owner allowlist, so a repeat run never returns a container outside that
  allowlist. Tenant-owned service containers remain outside the seeder's
  authority (see TOOLCHAIN-PIN-025).
  *Tests:* `spec/services/screenshots/seed_data/paid_spec.rb`.
  *Code:* `Screenshots::SeedData::Paid`.

- [x] **TOOLCHAIN-PIN-028** — A GitHub-hosted job SHALL use the runner's
  preinstalled PostgreSQL client when it matches the required major version.
  When it must install the client, it SHALL verify the PGDG signing key before
  trusting the repository, SHALL drop the repository when that key cannot be
  verified, SHALL bound and retry every apt command, and SHALL install the same
  major client package from the runner image's own archive when the repository
  is unusable, so a transient network failure cannot fail the job before its
  tests run.
  *Tests:* `spec/config/system_workflow_file_spec.rb`,
  `spec/config/ci_database_workflow_file_spec.rb`,
  `spec/config/mutation_workflow_file_spec.rb`.
  *Code:* `.github/workflows/system_tests.yml`, `.github/workflows/ci.yml`,
  `.github/workflows/test_prof.yml`, `.github/workflows/pr-screenshots.yml`,
  `.github/workflows/ephemeral_tests.yml`, `.github/workflows/mutation.yml`.

- [x] **TOOLCHAIN-PIN-029** — When the system-test job installs the browser
  runtime libraries required by Chrome, it SHALL install GLib and GTK from the
  package indexes already refreshed by the PostgreSQL client setup with bounded
  package-download settings, so browser verification is reproducible without
  an unguarded duplicate `apt-get update` or an unbounded package download.
  *Tests:* `spec/config/system_workflow_file_spec.rb`.
  *Code:* `.github/workflows/system_tests.yml`.

- [x] **TOOLCHAIN-PIN-036** — When required CI, system-test, and mutation jobs
  start PostgreSQL or Qdrant services, they SHALL pull the pinned images
  through Google's public Docker Hub cache. An unavailable image SHALL remain
  a failed setup prerequisite and SHALL NOT establish a passing test result.
  *Tests:* `spec/config/ci_workflow_file_spec.rb`,
  `spec/config/system_workflow_file_spec.rb`,
  `spec/config/mutation_workflow_file_spec.rb`.
  *Code:* `.github/workflows/ci.yml`, `.github/workflows/system_tests.yml`,
  `.github/workflows/mutation.yml`.

## Contract-Owned Agent CLI Versions

- [x] **TOOLCHAIN-PIN-030** — `bin/update` SHALL NOT write agent CLI versions
  into Paid-owned files, because those versions are declared by `agent-harness`
  installation contracts and a Paid-side pin would diverge from the version
  `agent-harness` was tested against.
  *Tests:* `spec/config/toolchain_pins_spec.rb`.
  *Code:* `scripts/lib/toolchain_pins.rb`.

- [x] **TOOLCHAIN-PIN-031** — When `bin/update` runs, it SHALL report each
  agent CLI's contract-declared version alongside that package's latest
  upstream release, distinguishing a contract that declares no version from one
  it could not read, so a lagging contract is visible and can be filed against
  `agent-harness`.
  *Tests:* `spec/lib/agent_contract_versions_spec.rb`.
  *Code:* `scripts/lib/agent_contract_versions.rb`, `bin/update`.

- [x] **TOOLCHAIN-PIN-032** — Paid SHALL declare `agent-harness` without a
  version constraint or Git source in `Gemfile` and record its exact published
  version in `Gemfile.lock`. When `bin/update --lockfiles` runs, Bundler SHALL
  resolve the gem through the normal update and package age checks. Other
  `bin/update` runs SHALL report the installed release and any newer version.
  *Tests:* `spec/config/toolchain_pins_spec.rb`.
  *Code:* `Gemfile`, `Gemfile.lock`, `bin/update`.

- [x] **TOOLCHAIN-PIN-033** — When the agent CLI contracts cannot be read,
  `bin/update` SHALL report that the check was skipped and SHALL complete its
  remaining checks, so an unavailable bundle does not block Paid-owned updates.
  *Tests:* `spec/lib/agent_contract_versions_spec.rb`.
  *Code:* `scripts/lib/agent_contract_versions.rb`, `bin/update`.

- [x] **TOOLCHAIN-PIN-034** — `bin/update` SHALL reconcile the devcontainer Oh
  My Pi installer's package and Bun runtime defaults against the `agent-harness`
  contract, and SHALL leave them unchanged when the contract supplies only part
  of that pair, so the devcontainer and the agent image install the same
  versions.
  *Tests:* `spec/lib/agent_contract_versions_spec.rb`,
  `spec/config/toolchain_pins_spec.rb`.
  *Code:* `scripts/lib/agent_contract_versions.rb`, `bin/update`,
  `.devcontainer/install-oh-my-pi.sh`.

- [x] **TOOLCHAIN-PIN-035** — When Paid adopts an `agent-harness` release for
  managed credential recovery, it SHALL verify the installed public provider
  capabilities and Codex credential metadata contract using synthetic native
  credentials, while preserving Claude and unsupported-provider capability
  behavior. Paid SHALL consume that public contract through an explicitly
  selected native store and its returned credential envelope, without adding
  provider HTTP or response-parsing wrappers.
  *Tests:* `spec/lib/agent_harness/authentication_release_contract_spec.rb`,
  `spec/services/runners/managed_credential_lifecycle_spec.rb`,
  `spec/requests/api/standalone_text_credentials_spec.rb`.
  *Code:* `Gemfile`, `Runners::ManagedCredentialLifecycle`.

## Report-Only Toolchain

- [x] **TOOLCHAIN-PIN-040** — `bin/update` SHALL report the latest available
  release of every language runtime pinned in `.tool-versions` — Ruby, Node,
  and Go — and SHALL NOT apply them, because a runtime upgrade is a deliberate
  migration.
  *Tests:* `spec/lib/upstream_registries_spec.rb`,
  `spec/config/toolchain_pins_spec.rb`.
  *Code:* `bin/update`, `scripts/lib/upstream_registries.rb`,
  `scripts/lib/toolchain_pins.rb`.

- [x] **TOOLCHAIN-PIN-041** — When a human deliberately upgrades Ruby, the
  `.tool-versions` pin, production-image Ruby argument, and agent-image Ruby
  source version and checksum SHALL agree. The agent image SHALL verify the
  downloaded source checksum, and the devcontainer image SHALL fail its build
  if its resolved Ruby version differs from `.tool-versions`, so stale built
  runtime images are actionable rather than hidden by source-only checks.
  *Tests:* `spec/config/toolchain_pins_ruby_runtime_spec.rb`.
  *Code:* `.tool-versions`, `Dockerfile`, `.devcontainer/Dockerfile`,
  `docker/agent/Dockerfile`.

## Safety Controls

- [ ] **TOOLCHAIN-PIN-056** — Before a published Temporal SDK is accepted for
  the JSON `~> 3.1` compatibility path (#5415), qualification SHALL demonstrate
  unmodified published dependency resolution with MultiJson `>= 1.21.2`, normal
  client loading, keyword-option conversion and explicit object-additions
  migration behavior in isolation, before the runtime owner's SDK/server
  matrix. An incompatible resolution SHALL retain its failure evidence and
  SHALL NOT authorize operating pin changes or imply quiescence acceptance.
  *Partial checks:* `docs/experiments/temporal-json3/json_api_spec.rb` covers
  only the JSON/MultiJson API prerequisite; published SDK acceptance remains
  open in `docs/experiments/temporal-json3/README.md`.

- [x] **TOOLCHAIN-PIN-050** — When a resolved version was published more
  recently than the configured quarantine period, `bin/update` SHALL report it
  and SHALL NOT apply it, so a compromised release yanked within hours is never
  adopted.
  *Tests:* `spec/lib/package_quarantine_spec.rb`.
  *Code:* `scripts/lib/package_quarantine.rb`, `bin/update`.

- [x] **TOOLCHAIN-PIN-052** — When `bin/update` updates the Ruby lockfile, it
  SHALL pass the quarantine period to the resolver as a cooldown rather than
  relying on an after-the-fact age report, because Bundler's own cooldown
  defaults to unset and would otherwise resolve to a release published minutes
  earlier. The period SHALL be rounded up to whole days so a partial day is
  never rounded away, and SHALL be passed as zero when the age check is
  skipped, so a configured cooldown is overridden rather than inherited.
  *Tests:* `spec/lib/package_quarantine_spec.rb`.
  *Code:* `scripts/lib/package_quarantine.rb`, `bin/update`.

- [x] **TOOLCHAIN-PIN-051** — When `bin/update` completes, it SHALL report
  every pin it held back and why, and SHALL offer a report-only mode that
  writes no files, so that a check-only run is a complete answer and requires
  no second manual sweep.
  *Tests:* `spec/lib/package_quarantine_spec.rb`,
  `spec/lib/update_script_spec.rb`.
  *Code:* `bin/update`, `scripts/lib/package_quarantine.rb`.

- [x] **TOOLCHAIN-PIN-053** — When the agent image downloads a GitHub-hosted
  release asset (ast-grep, scc, rathole, rtk, the OMP Bun runtime, or the
  Cursor artifact), it SHALL retry bounded transient transport failures with
  an escalating delay that outlasts a single curl invocation's retry window
  before failing the build, and SHALL verify each downloaded asset against its
  pinned SHA-256 checksum before installation.
  *Tests:* `spec/config/agent_image_build_script_spec.rb`.
  *Code:* `docker/agent/Dockerfile`, `docker/agent/scripts/fetch-release-asset`.

- [x] **TOOLCHAIN-PIN-054** — When the agent image downloads the PostgreSQL
  package repository signing key, it SHALL retry bounded transient transport
  failures before failing the build, and SHALL write the retrieved key to the
  repository's configured `Signed-By` path before installing packages from
  that repository.
  *Tests:* `spec/config/agent_image_build_script_spec.rb`.
  *Code:* `docker/agent/Dockerfile`.

- [x] **TOOLCHAIN-PIN-055** — When CI caches the installed ast-grep binary for
  test shards or dropped-shard recovery, the cache key and entry validation
  SHALL derive from `bin/install-ast-grep`, the file the pin registry and
  `bin/update` rewrite for ast-grep version and checksum updates, so a normal
  pin change invalidates the cache instead of serving the superseded version,
  and no workflow or cache configuration SHALL declare a second ast-grep
  version or checksum pin.
  *Tests:* `spec/config/ci_workflow_file_spec.rb`,
  `spec/config/ast_grep_installer_spec.rb`.
  *Code:* `.github/workflows/ci.yml`, `bin/install-ast-grep`.
