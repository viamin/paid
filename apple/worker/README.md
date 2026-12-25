# macOS worker image build

This directory holds the committed build recipe for the minimal macOS
verification worker image. The recipe pins every build input; the Packer
template is rendered from it; the provisioning scripts turn the pinned
vanilla macOS source image into a worker.

| File | Purpose |
|---|---|
| `recipe.yaml` | The single source of truth: every pinned build input |
| `template.pkr.hcl` | The rendered Packer template (regenerate with `--render-template`) |
| `provision/` | The provisioning scripts, run inside the guest in order |
| `smoke.sh` | The toolchain smoke checks, run in a disposable clone |

## Operator commands

```bash
# 1. Validate the committed recipe and the committed template.
bin/apple-image-build --validate

# 2. Record the approved Xcode artifact checksum in apple/worker/recipe.yaml
#    (a reviewed input update) and point the build at the local artifact.
export APPLE_XCODE_ARTIFACT_PATH="$HOME/Downloads/Xcode_27.2.xip"
export APPLE_WORKER_CONSOLE_USER=admin
export APPLE_WORKER_CONSOLE_CREDENTIAL='<console credential of the source image>'

# 3. Build the golden image.
bin/apple-image-build --build

# 4. Smoke the golden image in a disposable clone and write the build report.
bin/apple-image-build --smoke --report tmp/apple-image-build-report.json

# 5. Push the golden image and record it as a candidate image.
bin/apple-image-build --publish \
  --account <paid-account-id> \
  --executor-url https://guest-executor.internal/v1/jobs \
  --report tmp/apple-image-build-report.json
```

`--validate` runs anywhere and exits `3` while an operator input is still
missing, `1` when the recipe is invalid, and `2` for a usage error. The
other modes run on the Apple Silicon macOS that builds the image and need
Packer, the pinned Tart plugin, and Tart.

## What the build does not do

- It does not promote the published image. Promotion stays the existing
  smoke-test and operator approval gate.
- It does not enable a project. Project rollout stays the existing rollout
  flag and project mode.
- It does not prune another image, another cache, or the recovery partition
  to satisfy its own disk requirement; an unsatisfied host is reported.
- It does not publish the mutable development VM. Only the image the recipe
  builds is published, and it carries no project state.

## Rebuild, rollback, and retirement

A rebuild re-runs the same recipe and publishes a new digest; bit-identical
disk output is not presumed. To roll back, deprecate the new image and keep
the previous one active until the projects that use it move. To retire an
image, deprecate it with a future retirement time and retire it after that
window, or revoke it immediately for a security incident.

See
[`docs/rdrs/apple-worker-operator-guide.md`](../../docs/rdrs/apple-worker-operator-guide.md)
for the full operator procedure.
