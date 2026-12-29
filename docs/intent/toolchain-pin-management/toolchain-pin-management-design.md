---
parent: PAID
prefix: TOOLCHAIN-PIN
---

# Low-Level Design: Toolchain Pin Management

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment covers how Paid keeps pinned third-party tool versions current and
> consistent across the devcontainer, the `paid-agent` image, the production
> image, and GitHub Actions.

## Purpose

Paid pins the exact version of every third-party tool its build environments
install. Pinning is deliberate: reproducible images and checksum-verified
downloads are a supply-chain control, not an accident of convenience. The cost
of pinning is drift — a pin only stays correct if something reminds a human to
move it.

`bin/update` is that reminder. It resolves the current upstream version of
every pin Paid owns, applies the ones it can apply safely, and reports the ones
it cannot.

## Pin Ownership

Pins fall into three ownership classes, and the class determines what
`bin/update` is allowed to do.

**Paid-owned pins** live in Paid's own files and are Paid's to move:
`yarn`, `ast-grep`, `scc`, `rathole`, `rtk`, `codegraph`, and the PostgreSQL
server image plus its matching client packages. `bin/update` resolves the
upstream version and rewrites every file that carries the pin.

The app's JavaScript build manifest follows the same "pin only what we own"
rule. When a build tool package already carries its runtime transitively, the
manifest keeps the explicit tool package and omits the redundant direct
runtime dependency, so the dependency graph stays smaller without changing the
build entry point.

**Contract-owned pins** belong to the `agent-harness` gem. The versions of the
agent CLIs — Claude Code, Codex, OpenCode, Kilocode, Gemini, Copilot, Oh My Pi
(`omp`), `pi`, Cursor — and Oh My Pi's Bun runtime are declared by
`agent-harness` installation contracts and read at build time by
`scripts/extract-provider-install-contract.rb`. Paid does not pin them and must
not: a Paid-side override would silently diverge from the version
`agent-harness` was tested against. Paid declares the published gem in
`Gemfile` and records the exact release in `Gemfile.lock`. The regular
`bin/update --lockfiles` Bundler pass updates it with the other gems.
Release adoption verifies the installed public contract required by
Paid before relying on it, including managed-credential recovery metadata and
exchange capabilities. Codex recovery is invoked only against an explicitly
selected disposable native store, with its generation and account identity,
and Paid persists the returned credentials envelope through its existing
canonical-credential validation path. Where a contract lags real upstream,
`bin/update` reports the gap so it can be filed against `agent-harness`.

**Toolchain pins** — Ruby, Node, Go — are report-only. Moving them is a
deliberate migration with build, gem, and CI consequences that no automated
rewrite should decide.

Temporal's temporary source dependency uses Rust 1.100.1 and protoc 34.0 from
`bin/install-temporal-build-tools`, with per-platform download checksums. These
SDK build prerequisites are deliberate migration pins, outside automatic pin
updates. Remove their bootstrap and CI steps when a released native gem
replaces the source dependency; the Temporal orchestration segment owns that
release condition. Downloads retry bounded transient transport failures before
their pinned checksums are verified, so a one-off release-host error does not
prevent dependency installation.

### Published Temporal / JSON 3 qualification gap

The JSON 3.1 compatibility follow-up (#5415) remains separate from the current
JSON 2/source-pinned SDK operating recipe. Qualification must resolve a published
SDK with JSON `~> 3.1` and MultiJson `>= 1.21.2` in an isolated bundle, then load
the normal client and exercise both upstream and Paid converters before the
runtime owner's SDK/server matrix. Published metadata excluding JSON 3 is a
dependency failure, not a quiescence verdict. Installed gem metadata, native
bridges and operating pins must not be rewritten to manufacture compatibility.

Upstream's object-additions contract needs an explicit migration path because
JSON 3 removed that API. Keyword forwarding alone cannot establish compatible
decoding of existing histories. The [qualification record](../../experiments/temporal-json3/README.md)
defines the contribution and release evidence still required. This open gap
does not authorize upstream publication or an operating dependency change;
Issue #5326 owns runtime acceptance and #5358 owns isolated build capability.

## Consistency Groups

A single logical pin is usually written into several files with different
syntax, because the devcontainer, the agent image, the production image, and
the workflows each express it in their own idiom. Any update that touches one
file must touch all of them, or the environments diverge and only fail at build
time.

Pin locations are therefore declared once, as data, in a shared registry rather
than being rediscovered by each caller. The registry is what `bin/update`
rewrites and what the test suite asserts against, so a Dockerfile reworded past
its own registry pattern is caught by a failing test instead of by a silent
no-op update months later.

One file can also carry the same pin more than once: a workflow that declares
the pinned server in two service blocks. The registry reads every declaration
rather than the first one it finds, so a block that drifts away from the pin
is visible instead of hiding behind the block that still agrees, and a group
update reaches all of them.

The PR artifact check requires `BUNDLED WITH` in the Ruby lockfile and compares
its version with Bundler's checksum entry when present. An absent optional
checksum entry is valid; it must not fail the strict-shell check before that
case is handled. A missing required version or a mismatch remains blocking.

CI's ast-grep binary cache follows the same rule (TOOLCHAIN-PIN-055): its key
hashes `bin/install-ast-grep` and its entry validation replays the version that
file pins, so the registry's ast-grep rewrite is the only path that can change
what CI installs or caches. The workflow declares no ast-grep version of its
own, and a pin update invalidates the cache rather than reusing the superseded
binary.

## PostgreSQL Version Coupling

Required CI, system-test, and mutation services pull the pinned PostgreSQL and
Qdrant images through Google's public Docker Hub cache without changing
tenant-host service defaults.
Registry availability remains a setup prerequisite:
an unavailable image fails CI before tests and cannot establish a test verdict.
The shared pin registry retains the registry prefix when updating the PostgreSQL version.

PostgreSQL is the most tightly coupled group. The server image version pinned
in Compose and in every workflow's service block determines the client package
the images install. `pg_dump` aborts against a server of a newer *major*
version than itself; it tolerates a newer minor. The images nonetheless pin the
exact client build, because a reproducible image is worth more than that
tolerance is.

The client package version is *derived from* the server version but is not
mechanically constructible from it. PGDG publishes a distribution-specific
package revision that is not stable across releases — the same upstream
PostgreSQL release can be `-1.pgdg12+1` for one version and `-1.pgdg12+2` for
the next. The real revision must be resolved from the PGDG package index for
each target distribution; assuming a revision produces a package name that does
not exist and breaks the image build.

The same server pin also governs Paid's seeded PostgreSQL service-container
default. That declaration is a first-class member of the PostgreSQL
consistency group, not a separate source of truth. Existing service containers
and account allowlists are tenant configuration: a pin update changes the
default for new records and only migrates an allowlist that exactly equals the
previous complete default. It never rewrites an existing service container or
a customized allowlist. Operators update an existing container deliberately,
after its consumers drain.

The screenshot fixture dataset is the one deliberate exception, because it is
owned by its seeder rather than by a tenant: every run rewrites the fixture
owner's allowlist, so the seeder also converges its own PostgreSQL container
to the allowlisted image. A dataset seeded before a pin change is repaired by
the next seed run instead of drifting outside the allowlist that run writes.

The service-container reconciliation loop compares each running container's
reported image reference with its persisted requested image, and compares a
running PostgreSQL service's requested image with the current default. A
mismatch is reported with both references and a concrete operator action, but
is not replaced automatically: replacing a stateful PostgreSQL container could
lose its volume-backed data. This makes a stale seeded configuration, stale
pulled image, or out-of-band container replacement visible without confusing
source-pin consistency with runtime conformance.

GitHub-hosted jobs are deliberately looser. They use the runner image's client
when it already matches the required major version; otherwise they add the
PGDG repository at run time and install the client by major version only. A
matching preinstalled client lets tests proceed during a package-mirror outage,
while the fallback keeps jobs portable to runner revisions without that client.
That looseness is safe precisely because the binding constraint is a
major-version one; it is what keeps CI independent of the publication ordering
the images must wait on. The mutation workflow is one of those GitHub-hosted
jobs: its PostgreSQL service is a member of the shared pin group, so the pinned
server moves with every other workflow, and its client installation follows the
same contract as the CI and system jobs.

Browser system tests install the GLib and GTK runtime libraries in their
GitHub-hosted job. Those libraries are dependencies of the browser binary, not
application dependencies, so keeping their installation in CI makes the test
environment reproducible without changing the application runtime. The browser
runtime installation uses the runner's package indexes instead of issuing an
unguarded duplicate refresh, while retaining the same bounded package-download
settings as the client fallback installation.

That looseness needs one guard. The PGDG signing key is fetched at run time,
and a runner whose download fails must not publish an unverified key: apt then
treats the repository as unsigned, every later package operation fails with
"The repository ... is not signed", and the job dies before it runs a single
test. The installers therefore retry the key download, verify the key before
trusting the repository, and bound every apt command so a stalled mirror costs
minutes instead of the whole run. When the key cannot be verified, or the
repository itself is unusable, the repository is dropped and the same major
client is installed from the runner image's own archive. The major-version
constraint still holds, and a transient network failure no longer decides the
outcome of a CI run.

Updates stay within the pinned major version. A major upgrade changes the
client package name and requires a data migration, so it remains a human
decision; `bin/update` reports that newer majors exist and stops there.

## Safety Controls

Automated version bumps are a supply-chain attack surface, so the same controls
that already govern Paid's other pins apply to every pin this segment adds.

- **Quarantine.** A release must have been published for a minimum age before
  it is adopted, so that a compromised release yanked within hours is never
  picked up. A version inside the quarantine window is reported and skipped,
  never applied. Where the package manager enforces a cooldown natively, the
  same period is handed to it so the constraint binds during resolution rather
  than being reported once the lockfile has already been rewritten. Native
  cooldowns depend on the registry publishing per-version timestamps, so the
  age report remains a backstop for versions that carry none.
- **Checksum integrity.** Pins whose install path verifies a SHA-256 checksum
  are only rewritten when the new checksum is resolved from the same release
  the version came from, so version and checksum can never disagree.
- **Verified existence.** A resolved version is only written when the artifact
  it names is confirmed to exist upstream.
- **Resilient retrieval.** A checksum-verified release-asset download retries
  bounded transient transport failures before failing the image build.
  GitHub-hosted release assets route through a shared `fetch-release-asset`
  wrapper (`docker/agent/scripts/fetch-release-asset`) whose bounded attempts
  escalate their delay, riding out release-CDN 5xx windows that outlast a
  single curl's fast retries. Other build-critical upstream downloads use
  bounded curl retries before their consuming step. Each successful download
  still passes its pinned SHA-256 verification where a checksum is available,
  so a retry never weakens artifact integrity.
- **Hold, do not silently skip.** A pin whose registry pattern no longer
  matches its file holds the whole group and surfaces as a warning at the end
  of the run, rather than being treated as up-to-date — a silently unmatched
  pattern would report success while leaving the environment stale. The hold
  is deliberate rather than fatal so one stale entry cannot stop every other
  pin from being checked.

## Reporting

`bin/update` reports rather than acts whenever acting would be unsafe or
outside Paid's ownership: contract-owned versions lagging upstream, newer
PostgreSQL majors, Ruby and Node releases, and any pin held back by quarantine.
The report names the version, where it came from, and what the human's next
step is, so that "check for updates" is a complete answer on its own and does
not require a second manual sweep.

Ruby remains report-only, but a deliberate Ruby upgrade updates
`.tool-versions`, the production-image argument, and the agent-image source
and checksum together. The devcontainer's supported `3.4` base image is
checked at build time against `.tool-versions`; rebuilding an agent or
devcontainer image is therefore the actionable remediation for a stale
already-built runtime.
