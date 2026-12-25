#!/usr/bin/env bash
# Installs the pinned XcodeGen release. The archive is downloaded from its
# published URL and verified against the checksum pinned in the build recipe
# before it is installed.
set -euo pipefail

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

# The recipe records digests in the sha256:<hex> form; the checksum tool
# expects the bare hex digest.
bare_digest() {
  printf '%s' "${1#sha256:}"
}

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT

echo "==> Downloading XcodeGen ${XCODEGEN_VERSION}"
curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 15 --max-time 600 \
  "$XCODEGEN_URL" -o "${workdir}/xcodegen.zip"

echo "==> Verifying the XcodeGen archive digest"
echo "$(bare_digest "$XCODEGEN_SHA256")  ${workdir}/xcodegen.zip" | shasum -a 256 -c - >/dev/null ||
  fail "XcodeGen archive digest mismatch (expected ${XCODEGEN_SHA256})."

echo "==> Installing XcodeGen"
unzip -q -o "${workdir}/xcodegen.zip" -d "${workdir}/unpacked"
binary="$(find "${workdir}/unpacked" -type f -name xcodegen -perm +111 | head -n 1)"
[ -n "$binary" ] || fail "the XcodeGen archive did not contain an executable."
install -m 0755 "$binary" /usr/local/bin/xcodegen

reported_version="$(xcodegen --version | tr -d '[:space:]')"
[ "$reported_version" = "$XCODEGEN_VERSION" ] ||
  fail "installed XcodeGen version mismatch (expected ${XCODEGEN_VERSION}, got ${reported_version})."

echo "XcodeGen ${reported_version} installed."
