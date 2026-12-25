# Durable PostgreSQL recovery recipe qualification — 2026-12-25

Tracking: [#6287](https://github.com/viamin/paid/issues/6287). Proposal:
[RDR-087](../rdrs/RDR-087-coordinated-dependency-and-service-upgrades.md). Owning
design: [coordinated upgrades](../intent/coordinated-upgrades/coordinated-upgrades-design.md),
[proposed EARS](../intent/coordinated-upgrades/coordinated-upgrades-specs.md).
Machine receipt: [coordinated-upgrades-postgresql-recovery-2026-12-25.json](coordinated-upgrades-postgresql-recovery-2026-12-25.json).

## Status and boundary

Qualification receipt only, produced under the owner's 2026-12-11 "Accept and
authorize qualification" decision for the four disposable qualification
tasks #6285–#6288. RDR-087 remains **Accepted, not Final**. This record:

- proves feasibility of one bounded isolated PostgreSQL transition; it does not
  implement, activate or authorize any runtime upgrade capability;
- mutates no operating database or service: the operating database
  `agent_run_37762_attempt_0` was fingerprinted read-only before and after and is
  byte-identical, and every mutating statement the recipe issued targeted a
  `q6287_r37762_*` disposable fixture (enforced structurally, see below);
- changes no maintenance posture: existing maintenance stays report-only;
- leaves all opt-ins, security, CI, review and capacity controls unchanged.

Scope note: the issue body's dependency block lists acceptance of #6284, while
the [issue tree](../intent/coordinated-upgrades/coordinated-upgrades-issue-tree.md)
records #6287 as depending only on #6283 (accepted 2026-12-11; #6284 in turn
requires this receipt). The GitHub dependency summary reports zero blocking
dependencies. This receipt is the #6284 input; it does not close the Final gate.

## What was proved

One bounded, isolated same-major PostgreSQL data-format transition
(v1 → v2) on a durable-classified fixture service, covering:

1. unknown durability resolved as **durable**, with a guard that blocks any
   migration of the unbacked durable volume (blocked attempt recorded, zero
   mutations);
2. a logical backup (`pg_dump` custom format) with a **verified restore**
   (row-content digests match the source);
3. **custom configuration preservation** — including the discovered gap that
   plain `pg_dump` does not carry `ALTER DATABASE ... SET` settings, so the
   recipe captures `pg_db_role_setting` and re-applies it on every restore;
4. pre/post-upgrade acknowledged writes (25 + 10 + 15) recorded in a
   journal-first writer outside the service volume;
5. an **injected migration failure** after partial work, rolled back cleanly
   with zero acknowledged-write loss, then retried;
6. new-format writes, followed by an **injected canary failure** (stale v1
   consumer) that blocks adoption after new-format writes;
7. **forward recovery** (verified restore + journal replay + re-migration +
   clean canary) reaching zero acknowledged-write loss, with the recovered
   volume byte-digest-equal to the failed generation;
8. both invalid rollback strategies from UPGRADE-027 demonstrated and
   **rejected** with evidence: old binary on the upgraded volume, and blind
   old-snapshot restore (which would discard 25 of 50 acknowledged writes).

## Identities

| Identity | Value |
| --- | --- |
| Server | PostgreSQL 16.13 (Debian 16.13-1.pgdg13+1), aarch64, `server_version_num` 160013, UTF8, `data_checksums=off`, `wal_level=replica`, `max_connections=100`, `shared_buffers=128 MiB`, host `paid-svc-a3-s1-postgres:5432` (provided per-run service; no container image exists in this environment) |
| Client tools | psql / pg_dump / pg_restore 16.15 (Ubuntu 16.15-1.pgdg24.04+2) — same-major client/server skew, recorded as operated |
| Recipe source | [coordinated_upgrades_pg_recovery_recipe.rb](coordinated_upgrades_pg_recovery_recipe.rb), SHA-256 `ae9a21b778234f2b6be0803ebff25b6695a1d5643a197a0abb1b36ef384cb7a8` |
| Git revision at run | `df0f6d0c2550b82752af5f1367c5b6e3cbaa0e80` (base) with this branch's uncommitted recipe; the committed file's SHA-256 above verifies the run content |
| Runner | Ruby 3.4.13, aarch64-linux, agent run 37762 |
| Backup artifact | `pg_dump` custom format, 4406 bytes, SHA-256 `e4961951f9bd65e9be8fa1b5965b9ccce947e3a31fdb2a162fec81c787bf60f8`, 21 TOC entries, bounded below 16 MiB |

Connection credentials are never written to the receipt (the recipe refuses to
emit a receipt containing the password; `PGPASSWORD` is passed as environment,
never argv). The recorded username is the per-run service account
`paid_app_9748f9bf7c69b8637826d52d`.

## Resource limits

Every recipe session and fixture was bounded; the full list is in the machine
receipt's `resource_limits`:

| Limit | Value |
| --- | --- |
| Fixture database connection limit | 3 per fixture (`CREATE DATABASE ... CONNECTION LIMIT 3`) |
| `statement_timeout` / `lock_timeout` / `idle_in_transaction_session_timeout` | 15 s / 10 s / 15 s on every session (via `PGOPTIONS`) |
| Command wall-clock timeout | 60 s per subprocess (SIGKILL on overrun) |
| Dump size bound | 16 MiB (actual 4406 bytes) |
| Recovery window bound | 180 s (actual 1.436 s planned, 2.398 s incident) |
| Bounded write counts | 25 pre-upgrade, 10 post-backup/pre-fence, 15 new-format (50 acknowledged total) |

## How to reproduce

```bash
ruby docs/experiments/coordinated_upgrades_pg_recovery_recipe.rb \
  --database-url "$DATABASE_URL" \
  --tag <unique-tag> \
  --receipt-out <path>/receipt.json
```

Exit 0 with `overall_status: "passed"` is the qualification outcome; every
assertion failure aborts with a failed receipt and best-effort cleanup of the
tag's fixtures. The ephemeral driver spec
`.ephemeral-tests/coordinated_upgrades_pg_recovery_6287_spec.rb` (removed
before merge per the ephemeral-tests policy) wraps the same recipe:

```bash
bundle exec rspec .ephemeral-tests/coordinated_upgrades_pg_recovery_6287_spec.rb
```

## Walk-through and results

### Classification and the backup gate (UPGRADE-026)

The fixture service records no `durability_class`, so the recipe resolves
unknown durability to durable. Before any backup existed, a migration attempt
was blocked by the guard (`GuardBlocked: durable target requires a verified
backup before migration`); the step status is `blocked_as_required` and the
service row count was unchanged across the blocked attempt.

### Backup and verified restore

```bash
pg_dump -h paid-svc-a3-s1-postgres -p 5432 -U <user> -d q6287_r37762_service \
  --format=custom --file <workdir>/q6287_r37762_backup.pgdump
pg_restore -h paid-svc-a3-s1-postgres -p 5432 -U <user> \
  --dbname q6287_r37762_scratch <workdir>/q6287_r37762_backup.pgdump
```

Verification compared `COPY (SELECT ... ORDER BY ...) TO STDOUT` SHA-256
digests of `events` and `service_config` between source and restored volume
(match), and the dump TOC was readable. The restored scratch database's
`pg_db_role_setting` was empty: **plain `pg_dump` does not carry
`ALTER DATABASE ... SET` custom configuration**. The recipe therefore captures
the service's custom configuration (`search_path=public`, `work_mem=8MB`,
`statement_timeout=9500ms`) and re-applies it on every restore, then verifies
equality — the custom-configuration preservation requirement.

### Writes, journal and quiesce fence

The writer records each write in the journal database **before** committing it
to the service, then marks it acknowledged; an acknowledged write is therefore
always present in the journal outside the upgraded volume. 25 pre-upgrade
writes were acknowledged before backup; 10 further v1 writes were acknowledged
after the backup and before the fence — the logical-dump gap that only journal
replay can cover. Quiesce used a real fence
(`ALTER DATABASE ... SET default_transaction_read_only TO on`); one write
attempted during the fence was refused and never journaled, so refused writes
are unavailability, not write loss. A journal catch-up check confirmed zero
pending rows at the fence.

### Injected migration failure

The v1 → v2 migration runs as one transaction (`BEGIN TRANSACTION READ WRITE`),
adding `events.format_version`, backfilling the payload format marker, updating
`service_config`, and creating `event_tags`. The failure injection is a
connection GUC (`q6287.inject_migration_failure=on` via `PGOPTIONS`) read by a
PL/pgSQL block placed after the partial work:

```text
psql:<workdir>/migration_v1_v2.sql:17: ERROR:  q6287 injected migration failure after partial backfill
CONTEXT:  PL/pgSQL function inline_code_block line 4 at RAISE
```

The transaction rolled back completely: no `format_version` column, no format
markers, no `event_tags` table, `format_version` config still `1`, row count
unchanged, journal intact, zero acknowledged writes lost. The retry without
the injection applied cleanly.

### New-format writes and injected canary failure (UPGRADE-027)

After the fence was released, 15 new-format writes (payload plus
`format: v2`, plus `event_tags` rows) were acknowledged. The observation canary
then failed by injection: a stale v1 consumer probe validated its old
invariants against the upgraded volume and reported 50 format-marker rows, the
`format_version` column, and the `event_tags` table. Adoption was blocked, the
failed generation was re-fenced (it accepted no further writes), and bounded
recovery started.

### Forward recovery with zero acknowledged write loss

Recovery rebuilt a fresh volume from the verified backup: `pg_restore` into
`q6287_r37762_recovered`, custom configuration re-applied and verified equal,
journal replayed idempotently (50 journal rows; 25 inserted, 25 conflict-skipped
for pre-backup rows), migration re-applied, tag rows replayed (15), and the
clean v2 canary passed. The recovered volume's new-format digests are equal to
the failed generation's digests, and the set of acknowledged write IDs is
exactly the set present in the recovered volume: **50 acknowledged, 50 present,
0 lost**. Unavailability windows: 1.436 s planned upgrade, 2.398 s incident
recovery.

### Rejected invalid rollback strategies

| Strategy | Evidence | Outcome |
| --- | --- | --- |
| Restart old binary on the upgraded volume | v1 reader probe: 50 format-marker rows, `format_version` column present, `event_tags` present — the old reader cannot process new-format rows | Rejected; not a rollback |
| Blind old-snapshot restore | Restored backup without journal replay or migration: 25 of 50 acknowledged writes present, 25 missing (10 pre-fence + 15 new-format) — write loss 25 over the zero-loss bound | Rejected under the default bound |

### Cleanup

All five fixture databases (`service`, `journal`, `scratch`, `invalid`,
`recovered`) were dropped with `DROP DATABASE IF EXISTS ... WITH (FORCE)`; the
dump and work files were removed; a catalog query confirmed zero `q6287_*`
databases remain; the pre-run database list is preserved (nothing removed;
concurrent platform-created per-run databases are external additions, not
recipe targets). The recipe's command runner structurally rejects mutating SQL
outside the fixture set (cluster-level `CREATE/DROP/ALTER DATABASE` statements
must name a `q6287_*` fixture), so the recorded command log doubles as the
isolation proof: 186 recorded commands, zero mutating statements outside
fixtures, zero non-`SELECT` statements against the operating database.

## Write-loss accounting

| Quantity | Value |
| --- | --- |
| Pre-upgrade acknowledged | 25 |
| Post-backup, pre-fence acknowledged | 10 |
| New-format acknowledged | 15 |
| Acknowledged total | 50 |
| Refused during fence (unacknowledged) | 1 |
| Unacknowledged journal entries pending | 0 |
| Present in recovered volume | 50 |
| **Acknowledged write loss** | **0** |
| Delegated write-loss bound | 0 (default; no loss allowance was delegated) |

## EARS coverage mapping

- **UPGRADE-026** (durable-by-default; qualified recipe, verified restore,
  explicit availability/write-loss limits; zero accepted write loss by
  default): receipt fields `classification`, `verified_restore`,
  `resource_limits`, `write_accounting`, `recovery.unavailability_windows`;
  steps `backup_gate_guard` (blocked, unmutated), `backup`,
  `verified_restore`, `final_accounting`.
- **UPGRADE-027** (recovery after new-format writes preserves the bound; old
  image on the changed volume and blind old-snapshot restore are not valid
  rollback): receipt fields `injected_failures.canary_failure`,
  `invalid_rollback_rejections.old_binary_on_upgraded_volume`,
  `invalid_rollback_rejections.blind_old_snapshot_restore`,
  `recovery.zero_acknowledged_write_loss`; steps `new_format_writes`,
  `canary_failure_injection`, `recovery`, both invalid-rollback steps.
- **UPGRADE-038** (capability claims name their qualified coverage; missing
  capability stays visible): receipt field `coverage_claim` with the exact
  qualified transition and the uncovered list below.

The EARS checkboxes in the proposed specs remain unchecked: these claims are
qualification evidence for the #6284 finalization, not shipped runtime
contracts.

## Capability coverage statement (UPGRADE-038)

Qualified by this receipt: one isolated same-major PostgreSQL 16 logical
transition (pg_dump custom format + verified pg_restore + journal-first
acknowledged-write replay + transactional data-format migration) on disposable
per-run databases of the provided PostgreSQL service.

Not qualified and not implied: major-version upgrades (`pg_upgrade` or catalog
migrations); physical standby promotion, WAL replay or streaming replication as
the recovery mechanism; container image rollout or restart of an operating
service; concurrent multi-writer workloads, connection-pool cutover and drain
fences; Redis, Memcached, Elasticsearch, Temporal, Qdrant or any
non-PostgreSQL service; operating-database or production transitions. Services
without their own transition proof remain visible coverage gaps.

## Test-first evidence

The driver spec was authored before the recipe implementation existed. With
the implementation removed (reproducing the pre-implementation tree), the spec
fails first:

```text
$ bundle exec rspec .ephemeral-tests/coordinated_upgrades_pg_recovery_6287_spec.rb
An error occurred while loading ./.ephemeral-tests/coordinated_upgrades_pg_recovery_6287_spec.rb.
LoadError:
  cannot load such file -- /workspace/docs/experiments/coordinated_upgrades_pg_recovery_recipe
0 examples, 0 failures, 1 error occurred outside of examples    (exit 1)
```

With the implementation present, the same command passes: 1 example, 0
failures, 45.21 seconds, exit 0. Per the repository's ephemeral-tests policy
the driver spec is removed before merge, so CI did not execute it; the
reproducible entry point is the CLI command above, and the recipe itself
carries the assertions (`@spec UPGRADE-026 UPGRADE-027 UPGRADE-038` at its
entry point).

## Limitations and open gaps

- Single-writer, single-session fixture: concurrent writers, pool cutover and
  real drain fences are unproven (UPGRADE-024 fencing is #6286/#6293 scope).
- The journal database lives on the same PostgreSQL cluster as the fixture.
  It models an independently surviving journal; a real durable deployment must
  place the journal off the upgraded host before this recipe qualifies there.
- Recovery is logical (dump + replay), not physical WAL replay; restore-point
  fidelity is bounded by the journal's acknowledgement semantics
  (journal-first, at-least-once replay; acknowledged writes are never lost,
  unacknowledged recorded writes may materialize).
- The canary failure is an injected stale-consumer fault; real
  application-level health verification and post-adoption security recheck
  (UPGRADE-032) remain future implementation scope.
- No container images exist in this environment; the "image identity" is the
  provided PostgreSQL service, recorded exactly above. The devcontainer
  compose service remains an operating acceptance target that this run did
  not touch.
- The recipe is a qualification artifact, not runtime code: no production
  deployment exists, no worker restarted, no feature flag added.
