---
parent: PAID
prefix: TEST-SUITE
---

# Design: Test Suite Performance

## Purpose

Paid's non-system suite contains tens of thousands of examples. Repeated fixture
construction and queries accumulate across the suite, so the slowest individual
examples account for only part of the total. Reduce feedback latency while retaining every
distinct regression check, isolation boundary, and the 80% whole-suite coverage
floor. Keep local `bin/rspec` and separate system/performance checks available.

Examples with the same setup and operation may consolidate related assertions
without dropping the assertions or distinct failure scenarios. Similar names or
overlapping code coverage alone do not establish redundancy.
A cheaper retained check must catch the removed example's plausible regression;
use failure or mutation evidence where practical alongside code coverage.
Section-specific dashboard examples exercise the public `only:` interface for
the sections they assert, while default-response and cross-account integration
examples retain complete dashboard assembly. Avoid recomputing unrelated
sections in every component example.

Agent-execution activity specs scope persisted run lookup and container reconnect
setup to examples that execute an agent. Pure runner-name, fallback-order and
harness-command checks retain every scenario and assertion without inheriting
project/run factories. Other method-level examples retain their own persisted
scenario records and external-boundary setup as required.
Set the execution group's stable Ruby language and disabled-fallback defaults once
inside its fixture transaction; per-example refetch and rollback restore them
after scenario-specific language or fallback changes.

Authentication and fallback execution groups initialize their stable subscription
runner configuration once in a nested fixture transaction. Load a fresh user for
group initialization so cached associations on the outer shared fixture cannot
outlive a nested rollback. Each example refetches its user and creates fresh
issues, runs and mutable execution state; scenario-specific runner changes roll
back before the next example.

Circuit classification examples use a one-failure threshold when the assertion
is whether a failure counts. Separate multi-attempt examples retain the configured
three-failure transition, cooldown and recovery checks. This avoids repeating an
entire execution merely to expose the same classification decision.
Log-window examples may bulk-insert their boundary dataset while ordinary logging
and chunked-output examples retain the real logging interface. Boundary records
must belong to the current attempt so the test distinguishes the row-count limit
from the attempt-time filter.

## Execution

Specialist-job input selection is independent of the five disjoint RSpec
shards, combined coverage aggregation, system-test workflow, and security
workflow. Narrowing an irrelevant specialist job must not enable selective
test-impact analysis, weaken CodeQL, or reduce any of those required checks.

The runner startup-budget regression freezes its wall clock within the example,
so setup latency cannot consume the exact remaining budget under assertion.
The scope restores time afterward; application deadline calculations and both
timeout expectations remain unchanged (TEST-SUITE-029).

The assignment-update regression starts with an explicit control assignment and
verifies its persisted state before selecting the other variant. This guarantees
the existing-row update path is exercised regardless of randomized selection,
while retaining the same record and all existing assertions (TEST-SUITE-030).

Partition all non-system, non-performance spec files into five deterministic,
disjoint groups. Assign largest source files first to the least-loaded group,
using file bytes as a cheap structural estimate, not a correctness judgment or
promise of equal runtime. Each CI job has its own PostgreSQL/Qdrant services,
workspace and temporary files. Files and examples are never split across jobs.
Random ordering within a shard continues to expose order dependencies.

Each shard uses the existing RSpec runner, records a unique coverage command
name, and uploads raw coverage and JSON example timings even on failure. Disable
per-shard HTML formatting and partial-suite coverage thresholds only in shard
mode. A stable final `test` job requires every shard to succeed, verifies all
expected distinct coverage reports exist in either the flat single-artifact
download layout or the per-artifact directories used for multiple downloads,
then collates them with the original
Rails filters and enforces the existing 80% minimum. Missing reports, failing
shards, or insufficient combined coverage fail the final check. Separate query
performance specs run once. System tests run in a separate workflow.
Allow each shard and dropped-shard recovery execution path 360 minutes at the
GitHub job boundary. This remains a bounded failure window while leaving
headroom for hosted-runner contention beyond the normal shard duration and the
bounded setup retries; reaching the boundary still cancels the shard and fails
the stable final check.

Required pull-request jobs whose checkout failure would directly fail or fan
out into stable aggregate checks make one additional pinned checkout action
attempt after the action exhausts its built-in transport attempts. The recovery
uses the same revision, history depth and credential policy. It does not bypass
the checkout or any later validation, and exhaustion remains a failed job.

The shard matrix and dropped-shard recovery retry JavaScript dependency setup
at most five times, bounding each attempt to twenty minutes with increasing
delays. Each attempt runs in an isolated process group so timeout termination
also stops its package-manager descendants and reaps its owned session leader
before the next retry. Before launching setup or its watchdog, the wrapper
creates the configured temporary directory and requires both initial supervision
files to allocate successfully. Failed initial metadata allocation starts no
setup or watchdog process. Its watchdog runs in a separate owned session containing
both the timer and grace delay, acknowledges that session before cleanup can
target its process group, and retains its exact child PID from fork through
that acknowledgement so cancellation can terminate and reap startup ownership
without waiting for an attempt timer. The setup leader is likewise supervised
without a blocking wait that defers TERM or INT cleanup. The wrapper terminates
and waits for owned watchdog state on every success, failure, timeout, and
cancellation before returning. An exited successful leader with only zombie
descendants retains its exit status: those processes are already dead and belong
to their adopting reaper. Remaining live descendants still require termination
and prevent success. Retry
backoff and termination-escalation timers are likewise owned children: cleanup
terminates and reaps them before returning, including when the wrapper receives
TERM or INT. PID acknowledgements use builtin reads so cancellation cannot
re-enter Bash command-substitution parsing. The supervisor
sends TERM to only that owned group, follows with KILL after a finite grace
period for TERM-resistant descendants, and reports a timeout as a failed setup
attempt. This absorbs transient registry
and hosted-runner stalls without skipping setup or relaxing the shard's
360-minute job boundary.

Before the shard matrix starts, CI runs the complete MCP Registry contract in
its own bounded preflight job. That focused job retains the literal,
reviewed write-tool inventory and the read-only-definition exclusion check;
it is not generated from production write flags. It records elapsed time in
the job summary. Expensive shards depend on that job, so a failed contract
leaves them skipped rather than consuming their database, service, dependency,
and test budgets. The stable final test check reports a failed trusted
preflight as a failure, while remaining skipped when the preflight is
intentionally skipped for an untrusted pull request. Tool authors update the reviewed inventory whenever they
add, remove, rename, or change the write classification of an MCP tool.

The required preflight also runs the exhaustive ApplicationJob queue inventory
before impact planning and sharded tests, reusing its Ruby and database setup.
It retains explicit queue assignments, records elapsed time even on failure,
and propagates the original result through the existing shard dependency and
stable test gate. Local `bin/ci` runs the same inventory before lint and audit.

The same shard paths install the pinned ast-grep binary before running specs.
Each release-asset transfer has explicit connection and total-transfer bounds.
The existing finite, process-group supervisor retries the complete install and
reaps a timed-out curl descendant before the next fresh connection. The
downloaded archive remains checksum-verified before installation; exhausted
retries fail the shard rather than skipping structural-search coverage.

Every CI, system, screenshot, mutation, ephemeral, and profiling workflow that
installs the Temporal native build tools uses that same finite process-group
supervisor. A transient release download failure starts a fresh complete
installer attempt, while the installer keeps its pinned Rust, rustup, and
protoc versions, TLS defaults, checksums, and verification-before-execution or
extraction. Exhaustion remains a failed setup step, returning the final
installer attempt's nonzero status; it never represents a passing test or
profiling run. The installer remains a prepared-image manifest input, so
changing its bytes follows ordinary manifest invalidation rather than reusing
an incompatible prepared image.

Both shard paths restore the installed ast-grep binary from the GitHub Actions
cache before invoking the installer (TEST-SUITE-063). The cache key combines
the runner's operating system and architecture with a hash of
`bin/install-ast-grep`, which is the file `bin/update` rewrites for every pin
change, so a normal pin update changes the key instead of reusing a stale
entry. The cache holds one executable per version, OS, and architecture; a
restore is a hit only when the installer can execute that entry and it reports
the pinned version. A hit installs the binary with the same `sg` symlink and
performs no network transfer. A miss, wrong-version entry, or non-executable
entry falls through to the unchanged bounded, checksum-verified release
download, and only a successful download writes the cache entry, so a failed
installer never becomes a cached result. An entry that cannot be installed is a
miss as well: the installer reports the failure and falls through to the
bounded download instead of claiming a restore. A cache-service or cache-write
failure fails the restore step alone and leaves the bounded fresh install in
force.

## Platform-dropped shard recovery

GitHub Actions occasionally drops a matrix leg (or another job) entirely during
platform incidents: the job is never created, no check run appears, and the
matrix aggregate reports failure even though no test ran. A lightweight
`shard-status` job classifies each expected leg from the run's job list after
the matrix completes: a leg with no job is recoverable, a leg that ran and did
not succeed is failing, and an unclassifiable run (jobs API unavailable) fails
closed. A `shard-recovery` job then re-runs exactly the recoverable legs with
the same services, credentials, coverage command names, and per-leg artifact
contract as the matrix, keeping one shard identity per coverage report. The
final check treats recovery as satisfying only the missing legs: a real shard
failure, a failed re-run, an incomplete classification, or a still-missing
report still fails the check. Recovery never re-runs legs that executed.

Classification, recovery and coverage aggregation pair `always()` dependency
inspection with `!cancelled()`. Cancelled or superseded workflows cannot allocate
these runners or retain the concurrency slot needed by their replacement.
A recovery already in progress receives normal workflow cancellation; its
existing bounded process-group cleanup stops dependency attempts before another
attempt or test leg can begin. Per-leg artifact uploads retain their `always()`
guards so completed recovery work is reported truthfully, but they do not make
recovery itself eligible after cancellation. A cancelled recovery is not a
successful recovery and cannot satisfy the final coverage gate.

## System-suite infrastructure recovery

The GitHub-hosted PostgreSQL service can rarely return an empty protocol result
while Rails applies tenant context, surfacing from the adapter as a
`cmd_tuples` call on `nil`. A hosted browser process can also stall the suite
without returning an assertion or adapter failure. The system-test job bounds
each complete browser-suite attempt at 80 minutes and may retry the complete
suite after either condition, with three total attempts so repeated transport
faults remain bounded below GitHub's six-hour job maximum. Before each retry,
the job restarts the PostgreSQL service container identified by GitHub Actions'
job-service context and waits for it to accept connections; a missing or
unavailable container fails closed. A short increasing delay then gives the
hosted service time to settle. Any other failure exits immediately, and
exhaustion of the bounded attempts still fails the job. The recovery does not
skip examples or reinterpret assertion failures.

System-test workflow concurrency is scoped by workflow and pull-request ref.
A newer run for the same pull request cancels its queued or in-progress predecessor,
so obsolete revisions do not consume browser-runner capacity. Different pull
requests remain independent. Pushes to main use their own ref group and do not
cancel in-progress work. A cancelled run supplies no passing evidence; the latest
pull-request run must complete successfully for the current revision.

Allow the system-test job GitHub's six-hour maximum at the job boundary.
Dependency setup is separately bounded, while the browser suite can exceed the
former four-hour allowance on a hosted runner. The larger limit remains a
bounded failure window and does not change spec-level failure or retry behavior.

## Shadow test impact analysis

Contributor CI evaluates Crystalball predictions while all existing test shards,
query-performance checks, system tests and the 80% combined coverage gate retain
their authority. Shadow results are diagnostic evidence. A prediction failure
cannot turn a failing test into a pass or prevent the normal full run. The
reviewed fork is a `require: false` test dependency pinned to an immutable
revision in `Gemfile.lock`; a collector or
policy change changes the collection recipe and invalidates incompatible maps.

### Interfaces

`bin/rspec-impact` exposes plan, export and report operations over primitive JSON
files. It reuses `Paid::RspecShards` for scope and invokes the fork's CI API;
it never invokes Crystalball's custom RSpec runner. An opt-in collection hook
registers the strategy within the existing `bin/rspec-shard` execution. These
helpers run without booting Rails solely for planning or artifact validation.

`.github/test-impact-policy.json` on the trusted default-branch revision holds
mode, required full-workflow paths, freshness and the reviewed always-run spec
inventory. Its digest is part of the recipe. Candidate policy edits trigger
full fallback and cannot replace this trusted configuration. The proposed
initial workflow set is `.github/workflows/ci.yml` and
`.github/workflows/system_tests.yml`, plus any additional workflow the owner
requires for full verification.

### Collection through existing shards

Opted-in full main push runs register the collection strategy after the existing
`spec_helper` starts SimpleCov and before shared setup executes. Keep the normal
RSpec runner, TestProf adapters, FactoryBot definitions, transactional fixtures,
tenant enforcement and coverage counters. Collection retains raw example rows;
compaction cannot substitute for proof that every passed example was recorded.

For coverage-enabled collection runs, load Rails and the framework base classes
used by Paid before starting SimpleCov. Require their libraries individually;
`rails/all` registers unused engines and breaks application eager loading without
Active Storage configuration. Preserve the application's configured framework set
and verify real eager loading with collection enabled.
Native coverage snapshots then omit that framework
startup work while retaining application files loaded afterward. Do not boot the
Paid application, load its configuration or preload project code before coverage.
Ordinary runs, disabled coverage and the impact kill switch retain their current
startup order. Preserve one uninterrupted SimpleCov session without resetting
counters. Collector changes require the acceptance below. Bind the
startup decision helper into the recipe so maps from different startup behavior
cannot be combined. Focused timing evidence is insufficient for full-shard
acceptance or a claim of executed CI savings.

Each shard records the exact scheduled spec-file inventory and exports only
after normal RSpec JSON results exist. Export compares map rows with reporter
IDs, including examples within a file, and retains zero-example scheduled files.
The five inventories must form the complete disjoint non-system/non-performance
scope. A dropped-leg recovery uses the same collection/export recipe and shard
identity. Results from different producing runs or attempts cannot be combined.
Only primitive JSON maps accompany the existing shard artifacts; raw YAML maps
remain local to their producing job. Consumers reconstruct the expected baseline
inventory independently from its verified Git tree and pinned scope recipe,
then compare every shard's declaration with that inventory.

The recipe binds the fork revision, Ruby/tool versions, locked dependencies,
collector options, the impact CLI, shard algorithm, exclusions and conservative
prediction policy. Each record also binds repository, source SHA, CI run and attempt,
collection timestamp, shard count/index, scope and content digest. Candidate
artifacts from failed, cancelled or incomplete runs remain diagnostic material.
They cannot replace a trusted baseline.

### Rejected project-line collection candidate

The native Coverage strategy remains the default. The rejected candidate in
[Crystalball PR #8](https://github.com/viamin/crystalball/pull/8),
commit `8fec1fab2f42b19dfe1ec7143ef63696ee00c8a6`, adds an opt-in strategy to
count project-file line events without reading, resetting or replacing the
existing SimpleCov session. It reuses the same group lifecycle, including suite
setup, nested context setup and teardown updates to already-flushed maps.

On supported MRI Ruby, attach line traces to project instruction sequences and
their children. Discover already-loaded project methods and procs before the
suite, and attach to later project compilations before execution. Restrict paths
to the repository directory boundary; empty code objects need no trace. Stop
all owned traces on finalization or registration failure. Unsupported runtimes
make collection unavailable rather than silently producing a partial map.

This strategy must pass preloaded/dynamic code, nested blocks, threads, shared
hooks, repeated sessions and unchanged SimpleCov counter regressions before
adoption. The dependency pin and recipe change together. The 227-example
private prototype measured 30.46s native, 5.73s targeted and 3.69s uncollected,
with identical outcomes and no omitted native entries. The committed candidate
then exhausted a 45-minute full-shard attempt: 4,153 of 6,154 expected examples
were reported, including one interrupted example. Exit status was 1, with no OOM.
This candidate is not adopted for Paid; its small-workload result did not
establish acceptable full-shard cost. No trusted baseline was produced.

### Project-call collection candidate

[Fork PR #9](https://github.com/viamin/crystalball/pull/9) implements this
candidate. The implementation pins it for acceptance; automatic collection
remains disabled until the evidence below is complete.

An opt-in MRI collector may record project method, block and class-entry events
in scalar per-file counters instead of copying global Coverage snapshots. Target
project instruction sequences, including nested code; discover preloaded methods
and procs, retained precompiled scripts, and later compilations. A targeted
script-entry line covers top-level execution without call events; it does not
enable unrestricted project-line callbacks. Scripts without positive VM entry
line locations remain conservative dependencies of every example; they cannot
silently disappear from the map. Record project compilation as a
conservative file dependency even when its code has no entry events. Resolve
absolute paths within the repository directory boundary and include all threads.

Reuse the existing example and shared-setup lifecycle, including suite/context
setup and updates to maps flushed before context teardown. Keep one uninterrupted
SimpleCov session and preserve application counters. Stop every owned trace after
finalization or failed registration. Unsupported runtimes make collection
unavailable; they do not enable a broader global trace or partial baseline.

Entry events do not establish constant-read, passive-data or source-inspection
dependencies. Existing conservative input policy and always-run guards retain
their authority. Automatic collection remains disabled until the candidate passes
complete reporter-bound shard execution,
application coverage comparison, shared-setup regression injections and measured
collection-cost acceptance. Partial native maps can support diagnostics but
cannot establish complete dependency equivalence. Platform feasibility and small
probes do not establish full-shard or whole-CI savings (TEST-SUITE-041).

### Verified baseline publication

A small post-completion workflow verifies main push evidence and publishes a
complete baseline manifest with the five JSON maps. It runs only for this
repository's default-branch push runs and checks out trusted default-branch
code. It treats downloaded producer artifacts as bounded data and never executes
their code, scripts or dependency definitions. Its GitHub token needs only
contents/actions read permission; the existing artifact upload action publishes
within the evaluator's run. Candidate jobs receive no repository-write token.

Publication requires the exact repository, default branch, source SHA, producing
CI run/attempt and every required full-verification workflow to be complete and
successful. Missing, skipped, neutral, unavailable and truncated evidence are
unverified. A newer attempt supersedes older success. Recheck the default-branch
ancestry and attempts immediately before publication. A verified producer may remain
usable after main advances when it is an ancestor of the trusted evaluator and
the collection recipes match. Recheck that the producer and evaluator remain
ancestors of current main; divergent history or changed verification prevents publication.
The manifest identifies the verified revision; it does not assert that revision
is still the current head after publication. An incomplete or failed publication leaves the prior baseline available.

The verification proof uses the same required workflow identity and exact-head
contract as main-CI recovery (#5473): source revision, workflow paths, run IDs,
attempts and successful terminal results. Publication and recovery must agree on
that proof before selective execution can be enabled. The reviewed repository
policy declares the required workflows; rollout must verify it against the
project's recovery policy and retain their identities in the manifest. A policy
change invalidates its recipe. A PR-supplied workflow list is never authority.
The recovery state remains responsible for its verified revision, failure
sequence and merge blocker; a published map cannot clear that blocker.

The artifact-only publisher excludes native Temporal dependencies from its
frozen bundle setup. It evaluates JSON proof without a worker SDK; producer
workflows retain their required full application and native verification.

Consumers discover baselines by the reviewed publisher workflow identity and
successful default-branch run provenance, then verify artifact IDs and digests.
Search newest first for a recipe-compatible ancestor of the tested candidate.
Discover named artifacts through the repository index and bind their workflow-run
IDs to trusted publishers; do not list artifacts once per publisher. Search at
most eight candidate archives and accept at most 64 MiB of compressed archive
data in total. Exhausting either budget requires full fallback with
`baseline_search_budget_exceeded`; a small declared size cannot expand the
remaining download allowance. Per-archive decompression limits still apply.
An interrupted transfer cannot restore its byte allowance; retain full fallback
instead of starting another archive download.
Record skipped recipe and ancestry mismatches instead of interpreting them as
missing Git history. A malformed artifact or superseded producer proof remains
untrusted; searching cannot convert it into valid coverage.
Revalidate the producing workflows' latest attempts and terminal results before
trusting the manifest; unavailable or superseded proof causes full fallback.
An artifact name or producer-supplied success flag alone establishes no trust.
Archive handling accepts only the expected JSON entries, rejects traversal,
symlinks and duplicate entries, and bounds decompressed bytes before writing or
parsing. Retain the fork's 128-shard/64-MiB aggregate limits and reject excess.
The initial map freshness limit is seven days, with seven-day artifact retention.
Missing or expired artifacts cause full fallback. No CI dependency on the
operating devcontainer is added.

### Candidate prediction

Shard zero computes one plan before its normal RSpec command, including when
that leg executes through dropped-shard recovery. The other shards continue
their normal full work. Planning uses only the verified baseline maps,
reviewed policy and committed source delta; current candidate test results or
coverage cannot influence selection. The plan uploads with existing shard-zero
artifacts. Its absence is visible as unavailable shadow evidence in the final
report and never changes normal test execution.

Bind the plan to the exact candidate Git SHA, PR head, integration/base SHA,
baseline SHA, map/run digests, recipe and policy. Use GitHub's tested merge commit
for PR runs, so base integration changes are included. Compare complete trees
from the last verified green main revision to that candidate; never reduce the
delta to the latest commit, a PR-only merge base, or the working tree. Require
the baseline to be an ancestor of the candidate. Retrieve missing committed inputs with bounded, read-only Git operations and
record that cost; an incomplete fetch cannot justify narrowing the delta.
Unavailable commits, changed identity, divergent history or unverified provenance
cause full fallback.

The effective plan always includes changed/new spec files and omits deleted
spec files. Normalized file arguments preserve spaces and pass through an argv
array. No example or file cap may truncate a selection. Valid empty selections
remain distinguishable from unavailable evidence. Shadow mode still runs the
complete normal scope for either outcome.

Failure comparisons attribute examples to the originating spec in their canonical
RSpec IDs. Shared-example definition locations may point into support files and
do not identify the selected spec. Missing, malformed or out-of-scope example
identities leave missed-failure evidence unknown.

### Conservative input policy

Use full fallback for schema/migrations, Ruby dependencies and lockfiles,
configuration other than the routing inputs, CI/build/collector scripts, the
workflows that define or produce RSpec verification, factories and other test
files outside `spec/support/`, JavaScript and stylesheet sources, passive
data/document inputs outside the audited non-code inputs, and any unmapped,
invalid or unsupported path. Application ERB templates and Ruby test support
are mapped inputs, and routing inputs select a fixed consumer set; each is
described below. Ruby line traces do not establish dependencies for
native code, subprocesses, external data or file-content inspection. Preserve
an explicitly reviewed always-run inventory for structural/source-inspection
specs; an incomplete inventory remains a rollout blocker.

Constant assignments can change a test without executing the defining file
during that example: a constant's value is computed when the file loads, so an
example that only reads it never traces the defining file. Inspect bounded,
committed Ruby sources at both revisions with Prism and compare each changed
file's constant-assignment inventory: the lexical class/module namespace, the
assignment target and the parsed content of the value expression, including
heredoc bodies that lie outside the expression's source span. The file's
`frozen_string_literal` and `shareable_constant_value` magic comments belong to
the inventory, with their position among the file's constant assignments,
because they change the constant values that follow them without changing any
assignment. Any added, removed, moved, renamed or re-valued assignment, or a
changed magic comment in a file with constant assignments, retains full scope,
as does a file added or deleted while it contains constant assignments.
Unchanged assignments keep the file eligible only when every value expression
is statically evaluable, so its unchanged content yields an unchanged value.
Statically evaluable values are literals other than source-location keywords
such as `__LINE__`, and their interpolations from other static values; array,
hash and range literals of static values; lexically direct or absolute
references to constants assigned in the same file, whose every segment is a
constant name; numeric arithmetic and
ActiveSupport duration or byte-size methods on static operands; argument-free
`freeze`, `dup` and pure string conversions (`strip`, `squish`, `chomp`,
`downcase`, `upcase`, `to_s`, `to_sym`) plus `split` and `join` with static
arguments, where the receiver of each of these methods is a static literal or a
lexically direct or absolute same-file value constant named in upper case,
never a class or module whose same-named singleton method may be project code;
and the core or library factories
`Data.define`, `Struct.new`, `Set.new`, `Regexp.new`, `Regexp.union`,
`Regexp.escape` and `Arel.sql` with static arguments. `Data.define` and
`Struct.new` may carry a parameterless block containing only method
definitions; those methods execute, and are traced, when an example calls them.
Calls to project methods, any other block, conditional, compound or
multiple-target constant writes, and every other expression are not statically
evaluable and retain full scope. Same-file references are safe because every
referenced assignment is part of the inspected inventory. A cross-file
reference retains full scope: an unchanged file may compute the referenced
constant through project code whose body changes in the inspected file without
changing either assignment. A constant the same file mutates after assigning
is also not statically evaluable: a call, indexed, attribute or compound write
anywhere in the file whose receiver reaches a constant assigned there marks
that assignment non-static. The receiver reaches the constant when it names
the constant directly, or builds on stored-part reads of it (`WORDS[0]`,
`WORDS[0].upcase!`); a copy or derived value (`dup`, `deep_dup`, `merge`,
`match`, `keys`) severs the chain, so a mutation of a copy's container stays
eligible. A receiver also reaches the constant through a local variable,
block parameter, `for` index, defaulted method parameter or method parameter
supplied by a same-scope load-time call: an assignment
aliases the constant itself, a stored part selected through the closed
part-read calls, or a container literal holding it, while iteration
parameters receive whatever the receiver yields — and a shallow copy shares
elements, so that residual path stays accepted. A symbol-to-proc argument
runs its name on every yielded element, so a non-read-only name counts as a
mutation of the receiver's constant. Each reference resolves
through the lexical scope chain, innermost first, and a reference that
reaches the constant only as a call argument does not mark it unless that
argument flows into a parameter of a same-scope load-time call. A call is
exempt only when its name is one of the closed read-only method forms —
method names that cannot modify a receiver of any value class the static
grammar can produce, with the pure method forms above, comparisons, negation
and the Kernel object queries (`nil?`, `is_a?`) included — because an
unknown name, a custom class method on a factory constant and every write
form may mutate; `Hash#merge` reads stay full scope since `Set#merge`
mutates. The assignment's expression alone no longer determines the object
the file produces — the mutation may sit inside a method a load-time call
invokes, where neither the inventory nor the binding signature records its
body — so any change to a file that mutates its own constant retains full
scope.

Changes to class/module declaration identity, nesting or superclass, method
identities, class-body calls or class-body compound writes also retain full
scope: inherited behavior can change without executing the subclass file.
Calls and compound writes outside any method body at the top level of a file —
requires, load hooks, `RSpec.configure`, shared example and matcher
registrations — also run only at load time, so a changed top-level call or
compound write retains full scope for every changed Ruby input except spec
files, which always run themselves when changed. A compound write is the `+=`,
`||=` and `&&=` forms; a plain assignment is a call in the parsed tree and is
already covered. Compare declaration shapes at both revisions while keeping
method-only edits eligible. Invalid syntax or sources over 1 MiB also fall
back. A method-only edit in a file whose constants are unchanged and
statically evaluable remains eligible for prediction; a fallback retains the
raw proposal for measurement. The policy retains script/CLI tests plus known
cross-file guards for MCP tenant access, LLM routing, Temporal patches, source
contracts and dashboard dispatch. A real five-shard fixture demonstrates a
source-only regression missed by raw coverage prediction and detected by the
effective always-run selection. This closes known gaps without claiming the
repository-wide inventory audit is complete. Mapped Ruby source changes can
produce a shadow proposal, while the full run checks its omissions. Policy
fallbacks retain both the raw proposal and the effective full plan so reports
do not misstate potential selection as an authorized reduction.

### Mapped templates and test support

Rails compiles each ERB template into a method whose instruction sequence names
the template file, so project-call collection records a template in the
dependencies of every example that renders it, exactly as it records a Ruby
method. A changed ERB template under `app/` is therefore an ordinary mapped
input: prediction selects the specs that rendered it at the baseline, and a
new, renamed or never-rendered template has no recorded dependency and falls
back as an unknown input. Templates rendered by model callbacks, such as Turbo
broadcast partials, appear in nearly every example's dependencies and select
nearly the whole suite; that breadth is recorded execution, not a policy
choice.

Ruby files under `spec/support/` are recorded the same way: helper methods,
hooks and shared-example bodies execute as traced calls and blocks within
examples. They are eligible on the same terms as application and library Ruby,
including the constant, declaration and top-level-call comparisons above, so a
helper-method edit selects the examples that called it while a changed hook
registration, shared-example registration or `RSpec.configure` setting retains
full scope. Factories, fixtures and other test files remain conservative:
factory definitions are evaluated through a DSL whose attribute blocks are not
attributable to the factory file's changed definition.

### Routing inputs

`config/routes.rb` and drawn route files under `config/routes/` run once while
the application boots, so no example records them. A changed routing input is
declared to the predictor as a known input, excluded from the Ruby constant and
declaration analysis, and selects a fixed consumer set in addition to the
prediction and the always-run policy: every spec under `spec/requests/`,
`spec/routing/`, `spec/controllers/`, `spec/mailers/`, `spec/views/` and
`spec/helpers/`, plus every spec whose baseline dependencies include a
committed Ruby file under `app/`, `lib/` or `config/` that references
`url_helpers` or `Rails.application.routes` at the candidate. Request and
controller specs exercise route recognition, ordering, constraints and mounted
engines and render the views and partials whose path helpers a route change
can break; the url-helper consumers cover routes used by services, jobs and
models to build links. A renamed path helper used only by a template that no
web spec renders is outside this set, and the full run on the default branch
is its backstop.

### Evidence and promotion

Record selected files and fraction, changed paths, fallback reasons, immutable
identities and elapsed times for collection, export, publication, download,
prediction, boot and test execution. Compare whole workflow wall time and runner
minutes, including the publisher. Summing selected example durations is an
estimate and cannot stand in for an executed selected run. Measurements use
normal runners and include baseline freshness, warm/cold state and contention.

Use representative historical changes across input classes and baseline gaps.
Retain known failing-example evidence where available; a passing historical run
does not prove missed-failure detection. Inject bounded regressions in isolated
local acceptance runs, including suite/context setup, nested inheritance,
context teardown and shared factories. Compare predictions with the normal full
run and execute selected tests to verify detection. A failed example outside
the selection is a miss; missing or incomplete result evidence is unknown, not
zero misses. Real Paid SimpleCov/TestProf/FactoryBot acceptance retains existing
fixture semantics.

The shadow report states an explicit decision and its supporting revisions,
observations, gaps and rollback path. Enabling selective execution belongs to
issue #5474 and requires this evidence plus an explicit failure-handling decision.
An owner-authorized CI trial may use manual main-failure handling while #5473's
automatic recovery remains disabled; the acceptance record must state that gap.
Until then, full tests and full coverage remain required on every normal PR.
Automatic shadow collection and manual baseline rehearsals remain disabled
unless `PAID_TIA_SHADOW_ENABLED` is explicitly `true`. The exact-main bootstrap
below permits only its named full push and trusted baseline publication.
Keep automatic shadow disabled until
issue #5472 retains the paired full-run acceptance, coverage and cost evidence.
An owner kill switch disables prediction/collection without changing those
requirements. Draft/ready CI policy, human holds, review requirements, merge
permissions and infrastructure spend remain governed by their existing owners.

### Selective PR execution

Selective execution requires an explicit go decision and failure-handling
acceptance in the reviewed default-branch policy, a completed source-input
audit, and the separate `PAID_TIA_SELECTIVE_ENABLED` repository opt-in. The
acceptance record retains the recovery-rehearsal revision. The CI-only trial
requires `recovery_mode: manual` and an evidence reference under `docs/` ending
in `.md`; missing, unsupported or unsafe values retain full execution. Automatic
handling requires separate qualification under #5473. CI-only trials do not
require a Paid worker transition. Paid still requires enabled,
healthy recovery before automatically merging selected-test proof; CI trial
authorization does not relax that merge gate. The kill switch immediately
restores full verification. Main pushes always run the full suite and coverage
gate; selected PR evidence cannot publish a baseline.

Compute one immutable plan in the existing MCP inventory preflight and share it
with all five normal shards and dropped-shard recovery. Bind it to the workflow
run and attempt, tested merge commit, PR head and base, policy and baseline.
Read the tested base from the checked-out merge commit's first parent. PR event
and API base SHAs can be historical; they do not establish the current branch
tip. Keep target-branch identity and current default-branch tip checks: planning
requires the tested merge commit to integrate the current default-branch tip,
because a candidate created before a default-branch advance omits those changes
from its selected delta.

Before automatic shadow activation, `PAID_TIA_BOOTSTRAP_SHA` may opt one exact
main push revision into full collection. This breaks the map-bootstrap cycle
without enabling automatic collection for subsequent revisions. The existing
preflight supplies one collection decision to normal and recovered shards;
both kill switches take precedence. PRs, other branches and manual rehearsals
cannot use the bootstrap. The baseline publisher accepts only the matching
trusted main-push producer and retains all complete-green, verified-main
ancestry and recipe checks. Clear the SHA after retaining the verified baseline receipt.
This opt-in grants no selective-execution or merge authority.

Revalidate PR and target-branch identity in the final gate: the checked-out
merge commit, its parents, the PR head and the target branch must still match
the planned candidate. The final gate does not compare the tested base with the
live default-branch tip. The tested merge commit is immutable, so a
default-branch advance during the run cannot invalidate the executed receipts;
the advance instead retains full scope for the next plan and denies merge
authorization until a fresh run binds the current base. A compatible older
verified baseline remains eligible: include every intervening main change in
the cumulative delta. This does not establish that the current tip is healthy;
the merge gate still requires current verified main. Changed integration inputs,
an unverified baseline or unavailable proof require full fallback before
execution, or fail the final gate if already selected.

The shard runner intersects the authorized file selection with its normal
partition without truncation. A valid empty partition records an explicit
zero-work receipt instead of invoking RSpec with no file arguments. The stable
`test` check requires every planned current receipt and reporter result; skipped,
missing, duplicate, cancelled or stale legs cannot satisfy it. Selected PR
coverage is reported as selected scope and cannot satisfy the full-main 80%
coverage gate. System and query contracts remain mandatory.

An after-suite receipt records loaded files, not process success. The final
gate also requires successful shard jobs and finalized reporter results.
Full receipts are opt-in for CI so ordinary local RSpec filtering remains
available; an authorized selected execution always records its scope.

The final verification step names its scope in the existing job metadata. Paid
reads that step in the current CI attempt when authorizing a merge and rejects
missing, conflicting or incomplete scope for selective execution,
and requires enabled, available, healthy main recovery for selected results.
The scope record retains the tested integration and base revisions. Merge
authorization rechecks that base against current verified main, even when main
advanced after CI completed. A default-branch advance during the run therefore
leaves the final gate green while merge authorization still denies the merge
until a fresh run binds the current base.
This uses GitHub evidence and the existing main-recovery merge gate rather than
making CI call the operating devcontainer. The stable required check retains
its existing name, and planning uses an existing runner rather than another
job.

### Decisions and alternatives

| Decision | Chosen | Alternatives considered | Rationale |
| --- | --- | --- | --- |
| Prediction placement | Existing shard-zero setup, before tests | Another prediction job; prediction after full results | Avoids another PR job and freezes inputs before results are available. |
| Trusted publication | Small default-branch post-completion workflow | Publication inside the producing workflow; callback to Paid | Terminal workflow proof exists after completion; CI retains its normal availability and credential boundary. |
| Baseline storage | Existing GitHub Actions artifacts with verified manifest | Mutable cache key; new application database/blob store | Artifacts already carry run identity and retention; immutable IDs/digests bind consumed bytes. |
| Scope | File selection through normal RSpec | Crystalball's custom runner; example truncation | Retains existing execution, reporting and coverage behavior. |
| Evidence loss | Visible full fallback | Reuse incomplete maps; skip the report | Missing evidence cannot authorize a narrower verification scope. |
| Native snapshot cost | Preload Rails frameworks before coverage during collection | Full gem snapshots; a separate tracing strategy | Retains native shared-hook handling and application counters. Dependency changes invalidate the recipe; full-shard cost still needs acceptance. |
| Call-collection experiment | Opt-in targeted project entry events; no adoption before acceptance | Native global snapshots; targeted project line events | Entry events may reduce counter-copy and callback work while preserving coarse file dependencies. Full shard, coverage and regression evidence must justify adoption. |
| Constant-bearing Ruby changes | Full scope only when a file's constant inventory changes or a value is not statically evaluable | Full scope for any file containing a constant; full scope only when constant source text changes | Most Paid source files declare constants, so the presence rule forced full scope for nearly every method edit. Comparing source text alone would miss values computed by edited project methods, such as a timeout read from a model method. A closed static-value grammar keeps unchanged source equivalent to an unchanged value. |
| ERB templates and test support | Mapped inputs through project-call collection | Conservative fallback for every template and support change | Collection already records compiled templates and support helpers per example, so prediction can select their consumers; unmapped or new files still fall back as unknown inputs. |
| Routing inputs | Fixed consumer set: web spec directories plus specs depending on url-helper users | Full fallback; boot both revisions and compare route tables | Routes are drawn at boot and never traced. The fixed set covers route recognition and link building at roughly a third of the suite; a route-table comparison would be narrower but adds two application boots and route-diff logic to every routing change. |
| Development container, non-verification workflows and JavaScript manifests | Audited known inputs with always-run readers | Full fallback | They do not change how the RSpec shards execute: shards run outside the development container, the excluded workflows define or produce RSpec verification, and every shard installs and builds JavaScript and stylesheets regardless of selection. |
| Documentation Markdown | Audited known input across `docs/`, with every spec reader always-run and a reader-inventory guard | Intent Markdown only; per-document consumer mapping in the policy | Documentation-only changes otherwise rerun the whole suite although only a few specs read Paid's Markdown. Always-run readers reuse the existing audit mechanism; a consumer map would add policy schema and planner logic for a small reader set. The guard turns an unreviewed new reader into a failing check rather than a silent miss. |
| Default-branch advance during a run | Green final gate, denied merge authorization | Fail the final gate on any default-branch advance | The tested merge commit is immutable, so an advance cannot invalidate the executed receipts, and the merge gate still requires the tested base to equal current verified main. Failing the gate on the advance turned unrelated default-branch traffic into a red required check that no push of the PR could clear. |

### Open rollout decisions

- Confirm seven days as the initial freshness/retention policy; a shorter window
  increases conservative fallback on quiet branches.
- Confirm the required full-workflow set and its proof contract with #5473
  before implementation crosses that segment. CI proof must not diverge from
  recovery's verified revision/attempt interpretation.
- Decide the representative campaign and observation window from available CI
  history before declaring a go decision; the scoped local compatibility probe
  does not establish a CI runtime improvement.

## Individual test costs

Certificate behavior specs use the existing explicit test key-size parameter
while retaining real key generation, certificate signing, chain validation and
encrypted storage. Production key sizes remain unchanged. CLI specs inherit
Rails database configuration instead of demanding a DATABASE_URL or imposing
agent-container defaults. Keep cold-process boot and CLI checks where process
startup is part of the contract; do not replace them with application mocks.
Use the current Ruby directly when the target already loads Bundler, avoiding a
redundant `bundle exec ruby` wrapper. Suppress child-only profiler diagnostics
that would corrupt boot/coverage probe output while profiling the parent suite.

## Measurement and profiling

JSON timings make each shard's examples and durations inspectable. The existing
opt-in test-prof workflow must allow a full suite to finish within its timeout;
profiling does not relax normal CI requirements. Compare before/after focused
examples and actual CI wall time. Five jobs reduce latency at the cost of extra
setup runner minutes; they do not claim a fivefold reduction in total CPU work.

### Manual collector comparison

Collection must observe project code, not dependency installations or build
scratch files. After the normal Ruby cache restores, move the installed bundle
into the runner temporary directory without reinstalling gems. Preserve compiled
files and repair only installation-local path references. Keep build scratch
outside the checkout too. Bind this preparation helper into the collection
recipe and reject exported maps containing the dependency-cache namespace.

The existing manual test-prof workflow offers an `impact_pair` option alongside
the factory profilers. It uses the existing hosted runner and PostgreSQL/Qdrant
services rather than reserving the operating Paid host for long measurements.
Allow the manual profiler 360 minutes; its previous one-hour bound cannot cover
the observed complete suite. This changes no automatic CI gate or runner tier.

Run one complete existing shard twice at the same source revision and seed,
first without collection and then with CallStrategy. Retain the existing RSpec
entry point, SimpleCov session and fixture behavior. Use separate fresh databases
with identical schemas and restricted runtime roles, and fresh equivalent Qdrant
state. Set both Rails connection URLs from that leg's fresh database and verified
PostgreSQL credentials, preserving the normal database-configuration examples.
Refuse schema loading into an existing non-empty database or clearing a
reused service to make a leg look fresh. Record actual tool versions, resource limits and
cache preparation separately from execution. Install ast-grep through the same bounded
installer as normal shards and require its version before creating a database;
missing collector tools must not turn a paired leg into skipped integration tests.
Pass the repository's `PAID_TIA_DISABLED` variable into the profiler environment
so its existing kill-switch check can reject paired collection before database setup.

Preserve JSON results, per-example progress, raw coverage, raw maps and export
timings even on failure. Compare source/recipe identities, selected shard files,
reporter IDs, statuses and application coverage before computing a cost ratio.
Application coverage includes only normalized paths beneath the explicit checkout
root’s `app/` and `lib/` directories; external libraries and fixture paths cannot
satisfy or invalidate this comparison.
Include startup and process finalization, not only RSpec's reported duration.
Coverage-probe subprocesses write into separate temporary directories, preserving
the parent session and its single-session verification. Failed comparisons retain
a controlled evidence-rejection reason. Interrupted runs and missing or inconsistent
evidence remain incomplete. Passing
examples alone do not establish zero missed failures or selection savings.

Static-input review retains standalone UI-change detection, Apple live-plan
execution and dependency-image historical-recipe specs as explicit always-run
contracts. Mapping eligibility and trusted-measurement contracts also remain
always-run because implementation digests read source bytes without invoking
the changed method. These contracts read or execute Paid source outside the
parent example's traced calls. The frozen-response lifetime contract also remains
mandatory because its Ruby child executes the request implementation outside
parent coverage. Their inclusion must not depend on the current
presence of constants in that source. This coverage is one part of the source-input audit; the audit flag
remains false until the complete inventory and indirect readers are accepted.

The workflow emits experimental artifacts only. It cannot publish a trusted main
baseline, enable automatic collection or promote selective execution. Normal
full tests and the 80% aggregate coverage gate remain authoritative. Manual runs
queue without cancelling another profiler run. Existing factory profiler options
retain their behavior.

Normal test logging defaults to `info`, retaining application info, warnings,
and errors without formatting every SQL debug event. `RAILS_LOG_LEVEL=debug`
restores SQL diagnostics for investigation. This changes only test logging;
callbacks, query execution, tenant policy, and coverage remain enabled.
Validate the booted logger and actual SQL/application output in both modes,
and measure runtime, CPU, query counts, and coverage before adopting the default.
For isolated service workers, test stubs use the service's canonical configured
URL. Preserve network blocking and the intended simulated response rather than
contacting a shared development service.

## Open decisions

Use observed timing artifacts to refine balancing if source-size estimates cause
material skew. Broader shared-setup adoption requires direct profiles and isolation
evidence; do not globally bypass callbacks, tenant checks or validation.

## Reducing repeated work

CLI listing, help and invalid-argument checks run before Rails boot. Provider
metadata lives in one Rails-independent catalog shared with Runner; actual smoke
execution still delegates to the existing RSpec entry point, which boots Rails.
Apple preflight and project lookup retain Rails and database checks.

Reuse stable persisted setup graphs in profiled hotspot groups with the installed
test-prof `let_it_be` recipe and `refind: true`. Normal factories create the graph
inside a group transaction; each example refetches fresh model instances and
rolls its mutations back. Provisioning and command-execution scenarios share
project setup. Other cases retain lazy per-example setup. Preserve the existing system
access context during group initialization. Keep issues, agent runs and
scenario-specific records/settings per example, including creation overrides
under active-run uniqueness constraints. Preserve association identity within
each example. Do not share mutable model objects or disable callbacks/validations.

Prompt seed specs load the actual application default seed script once in a
test-prof group transaction. Per-example transactions isolate mutations; a
repeated synchronization check verifies stable prompt/version identities. The
PR scanner shares only its baseline project graph with its existing settings,
using fresh records per example instead of replaying a FixtureKit SQL snapshot.
Keep scenario-specific issues, runs, projects and configuration changes local
to each example. FactoryBot remains the record builder; no global seed dataset
or new data framework is required for these optimizations.

Focused Apple live-validation examples inject a subset of the actual scenario
matrix through the existing suite port, retaining network, capacity and reporting
evidence scaffolding. Keep a full default-suite integration
example to verify all scenario IDs and repeat counts. Capacity checks retain
the functional work that collects their samples; recovery checks retain their
real persistence and cleanup choreography.

Shell availability checks need only persisted authorization and clone-manifest
metadata. Create filesystem workspaces only for execution and path-validation
checks, with cleanup that never evaluates unused lazy setup.

HTTP retry tests record delays by replacing the external Faraday retry
middleware's timer. Keep real middleware, HTTP response sequences, retry counts,
backoff configuration and exhaustion behavior. Production timing is unchanged.

Profile model, queue and request factory cascades before selecting further shared
graphs. Reuse stable request account/user/credential/project configuration only
where overrides preserve its dependencies. Keep scenario records and roles per
example, and verify graph mutation isolation. Do not disable callbacks or alter
global factory defaults to reduce counts.

Queue host-saturation setup reuses one project per generated load batch. Host
occupancy retains a distinct active run and issue for every requested slot;
other accounts and independently constructed batches remain separate.

Auto-pick candidate selection and dashboard statistics specs reuse their stable
project configuration through group transactions and fresh per-example instances.
Candidate projects retain auto-pick enablement from creation. Dashboard accounts
and projects retain their original factory ownership relationships. Scenario
issues, runs, role changes, owner settings, and secondary projects remain local
to each example; isolation checks mutate configuration and create scenario rows
to verify that the next example starts clean.

Inbox queue and request specs share their matching baseline account, user and
project configuration. Project requests share only the baseline account and
user; request-created projects, credentials and nested actor overrides remain
per example. Agent-run creation activities share their Ruby project, retaining
per-example issues, runs, routing changes and owner settings. Fresh instances
and explicit association rebinding preserve each example's account and actor
identity.

Failure marking, pull-request creation, and issue-analysis activity specs reuse
an uncustomized project through the existing stable project context. Customized
nested project and owner overrides remain per example. The context also serves
provisioning scenarios; its generic name reflects the shared factory contract.
All business callbacks and rendering remain enabled in these measurements.

Anomaly-detection checks for the same token outlier can inspect persistence,
classification, logging, and notification from one detection. Keep cost, duration,
severity boundaries, stale baselines, and guardrail scenarios independent. The
historical runs still use normal factories in each retained example.
Effective-provider value tests instantiate a run directly because they only
exercise attribute normalization; the legacy alias integration retains a
persisted run and verifies its effective provider after reloading.

Prometheus status-matrix specs reuse seven distinct project/account graphs,
refinding each project per example. Runs, issues and scenario-specific terminal
records remain per example, preserving aggregation across accounts and mutation
rollback. Cache clearing and real collector queries remain enabled.

Git operations, partial-closeout analysis, dependency parsing, issue creation,
existing-PR completion, and issue enhancement reuse uncustomized project
configuration through the stable project context. Auto-pick service specs use
the enabled project variant. Installation, upstream-target, owner, and other
customized nested project overrides remain per example. Issues, runs, routing
credentials, comments, and scenario settings retain their per-example lifetime.

Simple status-scope checks use one persisted matrix across two projects and
accounts. Each named scope is checked against competing statuses, and by_status
is checked for every matrix entry. Active and finished membership use explicit
expected sets. Specialized claim, recovery, timeout, synthetic-run, and tenant
cases remain independent; all matrix rows use normal status factory traits.

AgentRun retry/planning lookup, broadcast/dispatch callbacks, synthetic-run
visibility/finish callbacks, execution-usage scopes and counter-cache groups reuse
only their uncustomized project configuration. Counter-cache sharing is scoped
to its two counter groups; unrelated workspace cases retain lazy setup. Each
example gets a fresh project instance and keeps its runs, issues and usage rows
local. Custom actor/TDD/priority fixtures and single-example graphs are unchanged.

## Prepared query plans

Repeated closeout-candidate checks use a scalar ID lookup and a bound evidence
predicate so ActiveRecord can prepare the statement. Retain the original open
state, evidence, project, hold and in-flight-work filters. A restricted-role
regression reuses the actual candidate statement across tenant A/B/A under a
generic plan; normal execution keeps PostgreSQL's automatic plan selection.

The default PostgreSQL test connection uses prepared statements, matching normal
Rails connection behavior. Reusing query plans avoids repeating planning work
across factory callbacks and service queries. Cached statements must continue to
read tenant context at execution time; an uncached client query warmed across
account changes verifies the server-side statement is reused with correct rows.
That regression forces generic planning only inside its test transaction and
checks the server reports at least eighteen executions of the generic plan;
normal connection plan selection remains unchanged.
Schema-mutating specs must keep statement and model-schema caches coherent at
their own mutation boundaries. Do not restore a suite-wide prepared-statement
opt-out to mask a local fixture problem. Existing complete DATABASE_URL routing,
transactional fixtures, callbacks, RLS roles and the aggregate coverage gate
remain authoritative.

### Audited non-code inputs

Markdown under `docs/` — LID intent, RDRs, guides, runbooks and reference
documents — is prose that Paid's application code does not read at runtime;
application code only names some of these paths in messages and links. The
reviewed source-input audit identifies every spec that reads or globs Paid's
own documentation Markdown and retains it in the always-run set: the operations
contract catalog (intent Markdown), the production configuration validator
(`docs/PRODUCTION_CONFIG.md`), the agent-image build script contract (remote
Docker guide), the Apple worker setup-guide request spec
(`docs/rdrs/apple-worker-*.md`), and the config, script, library and Paid
structural contracts. Empty regular UTF-8 Markdown uses the same audited-input
path; structural contracts still validate its contents.

Declare these paths to the predictor as known inputs, preserving any recorded
document-to-spec dependencies. This declaration does not remove a document from
the committed delta or omit a mapped consumer. Non-Markdown data under `docs/`
(API schemas, pacts, corpus manifests, ledgers), Markdown outside `docs/`,
executables, symlinks and unknown inputs remain conservative.

An always-run reader-inventory guard keeps the audit current. It scans committed
Ruby, Rake and ERB sources under `app/`, `lib/`, `config/` and `spec/` for
filesystem reads, globs and repository-root paths (joins, globs, `/` paths and
interpolated roots) naming Markdown or wildcard paths under `docs/`, and fails
when a reading file is a spec outside the always-run set or is runtime
application, library or configuration code. A new reader therefore requires a
reviewed always-run entry, or a design change for runtime readers, before it
merges. Script and CLI readers are exercised by their always-run contracts.
Paths built dynamically without a `docs` literal are outside the guard's
detection and rely on review.

The same audited-input path covers committed regular files (mode `100644` or
`100755`, at most 1 MiB) in three further classes that do not change how RSpec
shards execute:

- Development-container files under `.devcontainer/`. CI runs the shards on
  hosted runners, not in the development container.
- Workflow files under `.github/workflows/` other than the policy's required
  verification workflows, the baseline-publication workflow
  (`test-impact-baseline.yml`) and any workflow a required workflow calls
  through a local `uses:` reference. Those excluded workflows define, produce
  or publish RSpec verification and evidence and remain conservative, as do
  composite actions and the test-impact policy.
- The JavaScript package manifest and lockfile (`package.json`, `yarn.lock`).
  Every RSpec shard installs dependencies and builds JavaScript and stylesheets
  before running examples, whatever its selection, so a broken dependency fails
  every shard; specs that execute Node are always-run library contracts.

Their spec readers — configuration contracts for workflows, the development
container and toolchain pins — are always-run. The reader-inventory guard
covers these paths with the same rules, treating any read of them, not only
Markdown, as a read. It also covers reads of template source under
`app/views/` and `app/components/`: a spec that inspects template text rather
than rendering it records no dependency on the template, so it must be
always-run now that templates are mapped inputs.

### Configurable selected-PR shards

Authorized TIA-selected pull requests default to one RSpec shard. The repository
variable `PAID_TIA_PR_SHARDS` accepts integers 1–5; `5` restores the previous
five-shard layout without code changes. Missing or empty configuration uses one;
invalid values conservatively use five and remain visible in the plan summary.
Main pushes, shadow-only plans, disabled selection, recovery branches and full
preflight fallbacks retain five shards and the existing complete-suite contract.

The existing preflight validates selection before exporting one shard count and
matrix. Normal execution, dropped-job classification and recovery, reporter
verification and coverage use that same count. Verification rejects missing,
extra, mixed-count or stale receipts; reduced-count evidence cannot establish
full-suite/main acceptance. A distributed plan that becomes unavailable still
fails the selected-scope final gate rather than becoming a passing partial run.
Baseline collection and publication remain five-shard operations.

Each run retains candidate/run/attempt identity, selected and total file counts,
configured shard count and GitHub-observed shard/setup/test times in a summary
and artifact. Total runner time and shard wall time are distinct; failed jobs
and recovery remain visible. Missing or malformed timing data is unavailable,
not zero cost, and never changes the test verdict. Compare subsequent PRs by
selection size; an uncontrolled rollout does not establish causal savings.

Tune the repository variable in GitHub **Settings → Secrets and variables →
Actions → Variables**, or use `gh variable set PAID_TIA_PR_SHARDS --body 5`
to restore five shards. Use `--body 2` for two shards or `--body 1` to restore
the selected-PR default. This changes future preflight plans; it does not resize
an in-flight run. Removing the variable restores the one-shard default.

The CI summary and `rspec-shard-metrics.json` in the existing
`rspec-impact-shadow-report` artifact retain the rollout measurements. A workflow
or collection-recipe change can temporarily select full fallback until a compatible
healthy main baseline is published; those runs belong to the full-scope group.

## Watchdog recovery probe synchronization

Container-watchdog specs synchronize on observed watchdog progress instead of
fixed sleeps. The poll-error recovery probe waits for a bounded queue signal
pushed by the observed subsequent heartbeat poll, and a negative control
disables recovery after the first handled error so the follow-up poll never
completes; that control proves the bounded wait fails on its timeout rather
than passing on elapsed time, while the fixture still stops the watchdog it
owns. Specs waiting for a stop poll the shared stop flag under
`Timeout.timeout`. Remaining fixed sleeps are scenario durations — command
runtime and agent heartbeat cadence — produced by the monitored command's own
exec thread and outlasting the product deadline under assertion, because a
negative assertion (no timeout fired) can only be proven by time beyond the
deadline. Heartbeat activity attributed to the monitored command is produced
by that command's exec thread rather than a racing side thread. The watchdog
poll interval and execution limits are product behavior and stay unchanged.

## Shared queue adapter alignment

A job class caches the queue adapter it was handed, so the shared queue
dispatcher can end up pinned to an adapter that is no longer the shared one. A
group hook that swaps the shared adapter and restores it after the suite's
per-example cleanup ran leaves exactly that state behind: the dispatcher
delivers to a queue no spec reads, and the enqueued-job expectations report
zero deliveries even though the job was enqueued. The failure depends on the
random example order, so it surfaces as an order-dependent spec failure rather
than as a broken build.

The suite aligns the dispatcher with the shared adapter before each example, in
the outermost example hook, so the alignment happens after the previous
example's group hooks restored the shared adapter and before any group hook
installs its own adapter override. The per-example cleanup clears the queued
jobs of both the shared adapter and the adapter the dispatcher held, so a
swapped adapter leaves nothing behind for the next example. Group hooks that
deliberately run a job class against the native GoodJob adapter keep that
override: they install it inside their own example, after the alignment.
