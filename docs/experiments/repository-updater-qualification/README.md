# Repository updater qualification — #6285

This is the disposable qualification receipt authorized by accepted RDR-087. It
does not enable coordinated upgrades, change an existing bot, publish a pull
request, or mutate Paid services.

The fixture intentionally contains Ruby, Node, `.tool-versions`, Compose, and
GitHub Actions declarations. Its file digests and exact candidate commands are
in [the JSON receipt](receipt-2026-12-25.json). The accompanying permanent
contract test rejects a receipt that no longer describes the same files.

The fixture is an updater target, so its manifests are expected to move when a
candidate updater runs against a copy of it. When a fixture file changes,
refresh that file's digest in the receipt in the same change and record the
change under `fixture_changes_after_execution`, so the receipt keeps showing
which files the run used and how the fixture changed afterwards.

## Result

No repository updater is selected. The smallest proven set is therefore empty:
none of the candidates established the required coverage, repeatability, and
supported machine-readable evidence for repository-manifest ownership. This is
a revision from RDR-087's open candidate set, not a decision to integrate a
replacement.

- Paid agents were not qualified as a package updater: no bounded public
  machine interface or cost model was demonstrated.
- Dependabot Core could not be exercised because this environment has no Docker;
  its documented container boundary was not bypassed.
- Renovate 41.147.0 installed and reported its version, but rejected the
  available Node 24.18.0 before fixture extraction. Its attempted local CLI
  form also rejected positional repositories. Renovate remains a reference and
  candidate, not a dependency.
- Updatecli 0.127.0 performed an isolated dry-run from `ruby 3.4.0` to `3.4.1`.
  It is a potential custom-pin tool, but its exercised result interface was not
  a retained machine-readable receipt and it did not qualify as a manifest
  producer.

No candidate proved a Paid pin-registry compatibility group or producer handoff.
Accordingly, no manifest has an assigned producer. OSV-Scanner and Syft/Grype
remain separate, unqualified security-input work; updater coverage is not a
security conclusion.

## Re-run boundaries

Run candidates only against a temporary copy of `fixtures/`, use their public
CLI/configuration surfaces, and retain a replacement JSON receipt with versions,
commands, file hashes, exit outcomes, and any interface failure. Do not parse
human logs or internal APIs. Do not use repository credentials, create PRs,
alter existing bot configuration, or execute dependency scripts outside the
isolated qualification environment.
