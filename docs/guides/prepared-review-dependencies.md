# Prepared review dependencies

The opt-in Paid pilot prepares locked Ruby dependencies separately from a PR
review. Preparation has its own single-attempt identity and resource ceiling;
the review retains its existing 120-second installation allowance and normal
review/merge policy. The pilot supports the public `viamin/paid` repository on
the local development Docker backend at a configured infrastructure rate of zero.

Enable `prepared_review_dependency_builds` for the authorized preparation project.
Keep `prepared_review_dependencies` disabled until the build, cleanup, fresh
nonroot native/boot tests and published OCI identity pass preflight. Both flags
are off by default. Preparation and registration do not enable review selection
or select a project-wide default image.

## Prepare and inspect

Use `manage_review_dependency_image` with `action: prepare`, the project ID,
full source revision and `confirmed: true`. Only project administrators may
prepare or register images. The equivalent operator command is:

```sh
PROJECT_ID=19 USER_ID=3 ACTION=prepare CONFIRMED=true \
  SOURCE_REVISION=<full-commit-sha> bin/rails review_dependencies:manage
```

Preparation records its public input hashes, runtime/base identity, recipe hash,
limits, actor and terminal receipt. It uses the existing explicit-internet
network contract for package downloads, without provider credentials or a
Docker socket inside the build. Before repository code runs, a namespace-local
firewall allows public HTTP/HTTPS, blocks private/reserved IPv4 destinations
and disables IPv6. Loopback/Docker DNS remain available; enforcement failure
stops preparation. Native package setup precedes nonroot gem
installation. Gems live at `/opt/paid-review-dependencies/bundle`, outside the
review's ephemeral `/tmp` and workspace mounts. Selected reviews use that path
with a read-only root filesystem and Docker-enforced privilege restrictions.
Build-only environment overrides do not enter the reusable image.

Inspect receipts using `get_review_dependency_images`, or:

```sh
PROJECT_ID=19 USER_ID=3 bin/rails review_dependencies:list
```

| Status | Meaning |
| --- | --- |
| `queued` / `running` | Capacity is reserved; an active attempt cannot be duplicated. |
| `deferred` | Capacity or enqueue failure stopped preparation before resource creation; a new confirmed preparation request may requeue this unspent identity. |
| `failed` | The execution attempt remains spent. Unverified cleanup retains capacity until reconciliation. |
| `succeeded` | A local artifact exists with verified build-container cleanup; publication and review checks remain separate. |

The ceiling is 2700 seconds, one CPU, 3 GiB RAM and 128 PIDs. The initial
admission requires verified physical storage with at least 8 GiB free and
sufficient memory. The reserved worker rechecks authoritative VM memory and
storage before creation. Storage-reserve loss or execution controls terminate
owned work. Phase output is limited to 2 MiB during streaming; a transport
failure retains partial diagnostic evidence. No automatic retry increases these
limits or resets spent history.

The revised envelope authorizes one fresh pilot attempt. Its recipe identity
differs from the exhausted 900-second and 1800-second attempts; retain those
receipts and their original deadlines.

For an expired or failed attempt whose cleanup remains unverified, use the
confirmed `reconcile` action and build ID. Reconciliation checks the owned
resource label/token and independently verifies absence. It never builds an
image or renews an attempt. Successful unpublished artifacts are retained by
normal disk cleanup until their project records are deliberately removed.
Reconciling an unspent deferral preserves its eligibility for confirmed
preparation and retains the original deferral reason.

## Publish, register and select

Inspect the successful artifact and its receipt before authorizing registry
publication through the operator's existing process. A local image ID is not
an OCI registry manifest digest. Registration requires a published digest
reference resolving to the exact locally built image and architecture:

```sh
PROJECT_ID=19 USER_ID=3 ACTION=register CONFIRMED=true BUILD_ID=<build-id> \
  PUBLISHED_REFERENCE=ghcr.io/viamin/paid-review-dependencies@sha256:<manifest-digest> \
  bin/rails review_dependencies:manage
```

The tool returns an `agent_image_id`. After recording preflight evidence, enable
`prepared_review_dependencies` for the authorized pilot project. For one confirmed PR review, pass it as
`prepared_review_image_id` to `trigger_agent_run` with the PR's issue ID and
`goal: review`. The effective-policy notice and ordinary review confirmation
still apply. Coding, automatic reviews and acceptance recipes do not select
this image implicitly.

Provisioning checks the current registry status and provenance, selected host,
architecture and actual image identity. After cloning the actual PR head, Paid
checks the dependency files, complete vendored input set, runtime/ABI/platform
and a bounded nonroot `bundle check`. A source-only head change can reuse the
image when those inputs match; a prior review result cannot be reused for a
new head. A mismatch stops with an explicit unavailable outcome.

`get_agent_run` reports the selected identity and capability result. An
available bundle is environment evidence, not evidence that any test ran.
Record actual native/boot test commands and results independently, then retain
the authorized current-head review and cleanup evidence before operating rollout.
