#!/usr/bin/env bash
# Runs the toolchain smoke checks in a disposable clone of the golden image.
#
# The clone is disposable: the golden image is never booted and never written
# to. Guest commands run through the guest agent's RPC channel, so the
# published image needs no SSH path, and the collected facts are written as
# key/value lines for the operator driver, which compares them with the
# committed build recipe.
set -euo pipefail

# Tart prunes other images to make room for a clone unless this is set. The
# build never prunes another image to satisfy its own disk requirement.
export TART_NO_AUTO_PRUNE=1

readonly GOLDEN_VM="${GOLDEN_VM:-paid-macos-worker}"
readonly SCRATCH_VM="${SCRATCH_VM:-paid-macos-worker-smoke}"
readonly FACTS_FILE="${FACTS_FILE:?FACTS_FILE must name the file the facts are written to}"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

cleanup() {
  # The disposable clone is always destroyed, including on failure.
  kill "${RUN_PID:-0}" >/dev/null 2>&1 || true
  tart stop "$SCRATCH_VM" >/dev/null 2>&1 || true
  tart delete "$SCRATCH_VM" >/dev/null 2>&1 || true
}
trap cleanup EXIT

guest() {
  tart exec "$SCRATCH_VM" "$@"
}

record() {
  printf '%s\t%s\n' "$1" "$2" >>"$FACTS_FILE"
}

echo "==> Cloning the golden image into a disposable clone"
tart delete "$SCRATCH_VM" >/dev/null 2>&1 || true
tart clone "$GOLDEN_VM" "$SCRATCH_VM"

echo "==> Booting the disposable clone"
tart run "$SCRATCH_VM" >/dev/null 2>&1 &
RUN_PID=$!

for _ in $(seq 1 90); do
  if tart list | grep -E "^${SCRATCH_VM}[[:space:]]" | grep -q "running"; then
    break
  fi
  sleep 2
done
tart list | grep -E "^${SCRATCH_VM}[[:space:]]" | grep -q "running" ||
  fail "the disposable clone did not reach the running state."

echo "==> Collecting the toolchain facts"
: >"$FACTS_FILE"

macos_version="$(guest sw_vers -productVersion | tr -d '\r' | head -n 1)"
macos_build="$(guest sw_vers -buildVersion | tr -d '\r' | head -n 1)"
xcode_version="$(guest xcodebuild -version | awk 'NR == 1 {print $2}')"
xcode_build="$(guest xcodebuild -version | awk 'NR == 2 {print $3}')"
sdk_version="$(guest xcrun --sdk macosx --show-sdk-version | tr -d '\r' | head -n 1)"
xcodegen_version="$(guest xcodegen --version | tr -d '[:space:]' | head -n 1)"
executor_version="$(guest cat /usr/local/share/paid/paid-guest-executor.version | awk -F= '/^version=/ {print $2}')"
runtimes="$(guest xcrun simctl list runtimes | awk '/macOS/ {print $NF}' | paste -sd ',')"

for fact in macos_version macos_build xcode_version xcode_build sdk_version xcodegen_version executor_version runtimes; do
  [ -n "${!fact}" ] || fail "the guest did not report ${fact}."
done

record macos_version "$macos_version"
record macos_build "$macos_build"
record xcode_version "$xcode_version"
record xcode_build "$xcode_build"
record sdk_version "$sdk_version"
record xcodegen_version "$xcodegen_version"
record executor_version "$executor_version"
record simulator_runtimes "$runtimes"

echo "==> Destroying the disposable clone"
tart stop "$SCRATCH_VM" >/dev/null 2>&1 || true
tart delete "$SCRATCH_VM" >/dev/null 2>&1 || true

echo "Toolchain facts collected from the disposable clone."
