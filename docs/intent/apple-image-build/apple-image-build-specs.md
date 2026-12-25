# EARS Specs: Apple Worker Image Build

> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.

- [x] **APPLE-IMAGE-001** — When the committed build recipe is validated, the
  system SHALL reject a source image that is not pinned by an immutable digest,
  a builder plugin that is not pinned by version and digest, a toolchain
  artifact that is not pinned by an immutable digest, a disk build that
  deletes the recovery partition, a registry that is not private, a variant
  that ships unrelated simulator runtimes or extra tooling, a guest account
  that is an administrator or shares host paths or the host clipboard, and a
  capacity requirement that would leave less free host disk than the runtime
  admission minimum.
  *Tests:* `spec/services/apple_verification/image_build/recipe_spec.rb`
  *Code:* `AppleVerification::ImageBuild::Recipe`,
  `AppleVerification::ImageBuild::Recipe::Validator`

- [x] **APPLE-IMAGE-002** — When an operator input the recipe still needs is
  missing, the system SHALL report it as a gap that keeps the recipe valid,
  SHALL refuse to build the image, and SHALL complete the recipe once the
  operator records the approved artifact checksum.
  *Tests:* `spec/services/apple_verification/image_build/recipe_spec.rb`,
  `spec/bin/apple_image_build_spec.rb`
  *Code:* `AppleVerification::ImageBuild::Recipe`,
  `AppleVerification::ImageBuild::Build`

- [x] **APPLE-IMAGE-003** — When the Packer template is rendered, the system
  SHALL derive the source image reference, the builder plugin, the disk size,
  the recovery partition behavior, the resource envelope, and the pinned
  toolchain values from the committed recipe, and the committed template
  SHALL match the rendered template.
  *Tests:* `spec/services/apple_verification/image_build/template_spec.rb`
  *Code:* `AppleVerification::ImageBuild::Template`

- [x] **APPLE-IMAGE-004** — When the guest is provisioned, the system SHALL
  install only artifacts whose digest matches the committed recipe, SHALL
  install the guest executor artifact through the versioned artifact
  interface and record the installed revision, SHALL create a dedicated
  non-admin account with no Apple ID, no personal data, no host credentials,
  and no persistent secret-bearing keychain, SHALL disable the guest's
  clipboard sharing and host-facing services, and SHALL remove project
  checkouts, build output, credentials, and job secrets from the published
  image.
  *Tests:* `spec/services/apple_verification/image_build/template_spec.rb`
  (provisioning scripts are committed, pinned, and executable)
  *Code:* `apple/worker/provision/`

- [x] **APPLE-IMAGE-005** — When the build starts, the system SHALL compare
  the free host disk with the pinned download size, the provisioned disk
  size, and the runtime admission minimum before anything is downloaded or
  installed, SHALL report a host that cannot satisfy the requirement, and
  SHALL NOT prune another image, another cache, or the recovery partition to
  satisfy it.
  *Tests:* `spec/services/apple_verification/image_build/capacity_spec.rb`
  *Code:* `AppleVerification::ImageBuild::Capacity`,
  `AppleVerification::ImageBuild::Build`

- [x] **APPLE-IMAGE-006** — When the smoke runs, the system SHALL execute
  the toolchain and capability checks in a disposable clone of the golden
  image, SHALL destroy the clone afterwards, SHALL record the observed
  toolchain revisions, the provided capabilities, and the unavailable
  capabilities, SHALL cover the missing-capability case, and SHALL record a
  failing smoke when the golden image digest changed.
  *Tests:* `spec/services/apple_verification/image_build/smoke_spec.rb`
  *Code:* `AppleVerification::ImageBuild::Smoke`, `apple/worker/smoke.sh`

- [x] **APPLE-IMAGE-007** — When a build report is published, the system
  SHALL push the golden image to the registry the recipe approves, SHALL
  resolve the registry artifact identity from the registry, and SHALL record
  the toolchain, the capabilities, and the provenance of the published
  image.
  *Tests:* `spec/services/apple_verification/image_build/publication_spec.rb`
  *Code:* `AppleVerification::ImageBuild::Publish`,
  `AppleVerification::ImageBuild::RegistryIdentity`

- [x] **APPLE-IMAGE-008** — When the published artifact is bound to the
  image identity contract, the system SHALL keep the image digest in the
  local VM directory tree scheme, SHALL record the registry digest in the
  provenance under the registry manifest scheme, SHALL refuse a report whose
  image digest uses the registry scheme, and SHALL record the published image
  as a candidate that only the existing promotion gate can activate.
  *Tests:* `spec/services/apple_verification/image_build/publication_spec.rb`
  *Code:* `AppleVerification::ImageBuild::Publication`

- [x] **APPLE-IMAGE-009** — When the operator driver runs, the system SHALL
  report the pinned inputs, the operator gaps, and the outcome of the
  requested step, and SHALL exit with a distinct status for a failed step, a
  usage error, and a recipe that is still missing an operator input.
  *Tests:* `spec/bin/apple_image_build_spec.rb`
  *Code:* `bin/apple-image-build`
