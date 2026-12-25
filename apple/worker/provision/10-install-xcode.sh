#!/usr/bin/env bash
# Installs the approved, checksum-verified Xcode artifact into the guest.
# The artifact is the one the operator downloaded with their own Apple
# account; this script never reads an Xcode installed on a developer machine
# and never carries Apple credentials.
set -euo pipefail

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

# The recipe records digests in the sha256:<hex> form; the guest compares the
# bare hex digest the checksum tools print.
bare_digest() {
  printf '%s' "${1#sha256:}"
}

[ -f "$XCODE_ARTIFACT_PATH" ] || fail "the approved Xcode artifact is missing at ${XCODE_ARTIFACT_PATH}."

echo "==> Re-verifying the Xcode artifact digest"
actual_digest="$(shasum -a 256 "$XCODE_ARTIFACT_PATH" | awk '{print $1}')"
[ "$actual_digest" = "$(bare_digest "$XCODE_ARTIFACT_SHA256")" ] ||
  fail "Xcode artifact digest mismatch (expected ${XCODE_ARTIFACT_SHA256}, got sha256:${actual_digest})."

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT

echo "==> Expanding the Xcode artifact"
xip -x "$XCODE_ARTIFACT_PATH" >/dev/null
[ -d "${workdir}/Xcode.app" ] || fail "the Xcode artifact did not expand to Xcode.app."

echo "==> Installing Xcode"
rm -rf /Applications/Xcode.app
mv "${workdir}/Xcode.app" /Applications/Xcode.app
sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -license accept

echo "==> Verifying the installed toolchain"
reported_version="$(xcodebuild -version | awk 'NR == 1 {print $2}')"
reported_build="$(xcodebuild -version | awk 'NR == 2 {print $3}')"
[ "$reported_version" = "$XCODE_VERSION" ] ||
  fail "installed Xcode version mismatch (expected ${XCODE_VERSION}, got ${reported_version})."
[ "$reported_build" = "$XCODE_BUILD" ] ||
  fail "installed Xcode build mismatch (expected ${XCODE_BUILD}, got ${reported_build})."

reported_sdk="$(xcrun --sdk macosx --show-sdk-version)"
[ "$reported_sdk" = "$XCODE_SDK_VERSION" ] ||
  fail "installed macOS SDK version mismatch (expected ${XCODE_SDK_VERSION}, got ${reported_sdk})."

echo "Xcode ${reported_version} (${reported_build}) with macOS SDK ${reported_sdk} installed."
