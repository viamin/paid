---
parent: PAID
prefix: APPLE-IMAGE
---

# Low-Level Design: Apple Worker Image Build

The macOS verification worker is published as an immutable image. This
segment owns how that image is built: the committed build inputs, the
provisioning that turns a vanilla macOS source image into a worker, the
smoke checks that qualify the result, and the binding of the published
artifact to the existing image identity contract.

The image build adds no scheduler, no virtual machine abstraction, and no
remote shell. It reuses Packer, the Tart plugin, and the standard macOS
tools, and it produces one artifact: an immutable image the control plane
already knows how to select, provision, and audit.

## Committed build recipe

`apple/worker/recipe.yaml` is the single source of truth for the build. It
declares every input the image depends on:

| Input | Recorded as |
|---|---|
| Source image | Registry reference pinned by OCI content digest |
| Builder | Packer Tart plugin source and version, pinned archive digest |
| Disk | Provisioned size and the recovery partition behavior |
| Xcode | Version, build, SDK version, and the operator-approved artifact |
| XcodeGen | Version and a checksum-verified release archive |
| Guest executor | Name, version, artifact digest, and the guest protocol version |
| Capabilities | The capabilities the image provides and the ones it does not |
| Resources | CPU count, memory, disk, and the concurrent guest count |
| Guest account | The dedicated non-admin account posture |
| Network | Guest network mechanism and the enforced egress policy |
| Registry | The approved private registry reference and tag |
| Capacity | Free disk required before the build, download usage, and the runtime minimum |
| Sanitizer | The guest paths removed before publication |

`AppleVerification::ImageBuild::Recipe` validates the recipe and
`AppleVerification::ImageBuild::Recipe::Validator` rejects an input that is
unpinned, unsafe, or drifting: a source image without a digest, a build that
deletes the recovery partition, a toolchain artifact without a checksum, a
public registry, a variant that ships unrelated simulator runtimes, a guest
account that shares host paths or the host clipboard, and a capacity
requirement that would prune below the runtime admission minimum.

An input the operator still has to record is a gap, not an error. The
approved Xcode artifact checksum is the one such input: Xcode is not
redistributable, so the operator downloads it with their own Apple account,
and the recipe records the approved checksum in a reviewed input update. The
recipe stays valid while that gap is open, and the build refuses to run.

## Rendered Packer template

`AppleVerification::ImageBuild::Template` renders the Packer template from
the recipe, and the rendered template is committed at
`apple/worker/template.pkr.hcl`. The template clones the pinned source
image, grows the disk to the declared size with the recovery partition
relocated, uploads the operator-provided Xcode artifact, and runs the
provisioning scripts with the pinned values as environment variables. The
committed template and the rendered template are compared in the specs, so
the pinned inputs cannot drift from the template that runs.

## Provisioning

The provisioning scripts run inside the guest, in order, and fail closed.
`00-verify-inputs.sh` verifies the Xcode artifact digest, the source guest
revision, and the guest disk headroom before anything is installed.
`10-install-xcode.sh` expands the verified artifact, installs it, accepts
its license, and checks the reported version, build, and SDK.
`20-install-xcodegen.sh` downloads the pinned XcodeGen release, verifies its
checksum, and installs the binary. `30-install-guest-executor.sh` installs
the pinned guest executor artifact through the versioned artifact interface,
records the installed revision, and registers the service.
`40-configure-guest-account.sh` creates the dedicated non-admin account and
locks the guest against host interaction. `50-sanitize-image.sh` removes
project state, build output, credentials, and job secrets, and disables
remote login so the published image has no host-reachable credential path.

The guest executor artifact is installed with its RPC component only. The
clipboard sharing component stays off, so the guest never exchanges
clipboard content with the host, and the disk-resize component stays off, so
the published image keeps the disk layout the recipe declares. The RPC
channel is an operator-side build tool: the control plane reaches the guest
only through the image's HTTPS guest executor endpoint.

The guest account is created without an Apple ID, without personal data,
without host credentials, and without a persistent secret-bearing keychain.
The account has no usable password, so no session is entered automatically
and the executor enters the dedicated session at runtime with a runtime
credential. The guest disables Screen Sharing, Remote Management, and File
Sharing, which are the host-facing services that would otherwise share the
host clipboard or expose host volumes.

## Capacity validation

`AppleVerification::ImageBuild::Capacity` reads the free host disk and
compares it with the recipe before the build starts. The check accounts for
the pinned download size and the provisioned disk, and it also requires the
free disk that remains after the build to stay at or above the runtime
admission minimum for cloning a worker. A host that cannot satisfy the
requirement is reported. The build never prunes another image, another
cache, or the recovery partition to make room, and the disposable clone sets
`TART_NO_AUTO_PRUNE` so Tart does not reclaim other images either.

## Smoke checks

`AppleVerification::ImageBuild::Smoke` runs the toolchain checks in a
disposable clone of the golden image. The golden image is never booted and
never written to; the clone is destroyed afterwards, including on failure.
The smoke records the observed macOS, Xcode, SDK, XcodeGen, and executor
revisions, compares them with the recipe, and checks that the image is
macOS-only.

The smoke also covers the missing-capability case. The generated-project
operation belongs to the generated-project operation work and is not
admitted by the closed guest protocol, so the smoke proves that the
protocol refuses it instead of dispatching it, and the image records the
capabilities it does not provide.

The golden image digest is compared before and after the smoke, so an
unchanged golden image is part of the evidence. The build report binds the
recipe digest, so a published image can be traced back to the exact
committed inputs that produced it.

## Publication and identity binding

`AppleVerification::ImageBuild::Publish` pushes the golden image to the
approved private registry and records the published artifact.
`AppleVerification::ImageBuild::RegistryIdentity` resolves the registry
artifact identity from the registry itself, and
`AppleVerification::ImageBuild::Publication` binds that identity to the
existing `AppleVerificationImage` contract.

Two digest schemes meet here and are never treated as interchangeable:

| Digest | Scheme | Meaning |
|---|---|---|
| `AppleVerificationImage#digest` | `vm_directory_tree` | The digest the operator setup preflight recomputes over the local Tart VM directory |
| `provenance["registry_digest"]` | `oci_manifest` | The digest of the pushed registry manifest |

The publication refuses a report whose image digest uses the registry
scheme, and it records both digests under their own scheme names. The
publication also refuses a report that was produced from a different recipe,
that reports a toolchain other than the recipe's, that claims a capability
the image does not provide, that does not report the unavailable
capabilities, or whose smoke test did not pass.

The recorded image stays a candidate. Promotion stays the existing
smoke-test gate, and project rollout stays the existing rollout flag and
project mode. The image build never promotes an image and never enables a
project.

## Rebuild, rollback, and retirement

A rebuild re-runs the same recipe: the same source digest, the same
artifact digests, and the same envelope produce a functionally equivalent
image. Bit-identical disk output is not presumed, so a rebuild publishes a
new digest and a new image record. The rollback target is the previously
published image: the operator deprecates the new image and keeps the old
one active until the projects that use it move. Retirement follows the
existing image lifecycle: an active image is deprecated with a future
retirement time, retired after that window, or revoked immediately for a
security incident.

## Decisions & Alternatives

| Decision | Rationale | Alternative rejected |
| --- | --- | --- |
| Keep the build inputs in a committed recipe and render the Packer template from it | One reviewed file pins every input, and the specs can prove the committed template still matches it. | Hand-written template with duplicated pins, which drifts from the recipe the moment an input changes. |
| Treat the approved Xcode artifact checksum as a gap instead of a validation error | The operator supplies the artifact; the recipe stays reviewable while the input is outstanding, and the build refuses to run until it is recorded. | A placeholder checksum, which would let a build claim an artifact it never verified. |
| Install the guest executor with its RPC component only | The clipboard sharing component would let the host read the guest clipboard, and the disk-resize component would change the published disk layout. | The full agent component set, which trades guest isolation for convenience. |
| Publish to a private registry and record the registry digest separately from the image digest | The preflight recomputes the image digest over the local VM directory; treating the registry manifest digest as the same identity would make the two schemes interchangeable and wrong. | Storing the registry digest in the image digest column, which breaks the preflight's identity check. |
| Run the smoke in a disposable clone and compare the golden digest before and after | The published image is qualified without writing to it, and the comparison is the evidence that the smoke changed nothing. | Running the smoke inside the golden image, which would mutate the artifact under qualification. |
| Report an unsatisfied disk requirement instead of pruning | The build must not reclaim another operator's image or cache, and the recovery partition must stay intact. | Automatic pruning to fit the build, which silently destroys another image. |
| Keep the published image a candidate | Promotion already requires a passing smoke test and an operator decision; the build is not that decision. | Promoting the image at publication, which would fold the approval gate into the build. |
