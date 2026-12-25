#!/usr/bin/env bash
# Verifies the pinned build inputs inside the guest before anything is
# installed. The script fails closed: a missing checksum, a drifted source
# image, or insufficient guest disk stops the build instead of installing an
# artifact that was not verified.
#
# Every value arrives as an environment variable rendered from the committed
# build recipe (apple/worker/recipe.yaml) by the Packer template.
set -euo pipefail

readonly REQUIRED_VARS=(
  SOURCE_MACOS_VERSION
  SOURCE_MACOS_BUILD
  XCODE_VERSION
  XCODE_BUILD
  XCODE_SDK_VERSION
  XCODE_ARTIFACT_PATH
  XCODE_ARTIFACT_SHA256
  XCODEGEN_VERSION
  XCODEGEN_URL
  XCODEGEN_SHA256
  GUEST_EXECUTOR_VERSION
  GUEST_EXECUTOR_URL
  GUEST_EXECUTOR_SHA256
  GUEST_EXECUTOR_PROTOCOL_VERSION
)

# Free guest disk the installation needs on top of the source image.
readonly REQUIRED_FREE_GIB="${GUEST_MIN_FREE_GIB:-40}"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

# The recipe records digests in the sha256:<hex> form; the guest compares the
# bare hex digest the checksum tools print.
bare_digest() {
  printf '%s' "${1#sha256:}"
}

for name in "${REQUIRED_VARS[@]}"; do
  [ -n "${!name:-}" ] || fail "${name} is not set; the build recipe must pin it."
done

[ -f "$XCODE_ARTIFACT_PATH" ] || fail "the approved Xcode artifact is missing at ${XCODE_ARTIFACT_PATH}."

echo "==> Verifying the approved Xcode artifact digest"
actual_xcode_digest="$(shasum -a 256 "$XCODE_ARTIFACT_PATH" | awk '{print $1}')"
[ "$actual_xcode_digest" = "$(bare_digest "$XCODE_ARTIFACT_SHA256")" ] ||
  fail "Xcode artifact digest mismatch (expected ${XCODE_ARTIFACT_SHA256}, got sha256:${actual_xcode_digest})."

echo "==> Verifying the source guest revision"
guest_version="$(sw_vers -productVersion)"
guest_build="$(sw_vers -buildVersion)"
[ "$guest_version" = "$SOURCE_MACOS_VERSION" ] ||
  fail "source guest macOS version mismatch (expected ${SOURCE_MACOS_VERSION}, got ${guest_version})."
[ "$guest_build" = "$SOURCE_MACOS_BUILD" ] ||
  fail "source guest macOS build mismatch (expected ${SOURCE_MACOS_BUILD}, got ${guest_build})."

echo "==> Checking the guest disk headroom"
free_gib="$(df -g / | awk 'NR == 2 {print $4}')"
[ "$free_gib" -ge "$REQUIRED_FREE_GIB" ] ||
  fail "guest has ${free_gib} GiB free; the installation needs at least ${REQUIRED_FREE_GIB} GiB."

echo "Build inputs verified."
