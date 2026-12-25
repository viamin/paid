#!/usr/bin/env bash
# Installs the pinned guest executor artifact through the versioned artifact
# interface recorded in the build recipe, and records the installed revision.
#
# The artifact is installed with the RPC component only. The clipboard sharing
# component is deliberately not enabled, so the guest never exchanges
# clipboard content with the host. No guest protocol is defined here: the
# installed artifact must serve the closed protocol version the recipe pins.
set -euo pipefail

readonly REVISION_FILE="/usr/local/share/paid/paid-guest-executor.version"
readonly PLIST_PATH="/Library/LaunchDaemons/org.paid.tart-guest-agent.plist"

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

echo "==> Downloading the guest executor artifact ${GUEST_EXECUTOR_VERSION}"
curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 15 --max-time 600 \
  "$GUEST_EXECUTOR_URL" -o "${workdir}/guest-executor.tar.gz"

echo "==> Verifying the guest executor artifact digest"
echo "$(bare_digest "$GUEST_EXECUTOR_SHA256")  ${workdir}/guest-executor.tar.gz" | shasum -a 256 -c - >/dev/null ||
  fail "guest executor artifact digest mismatch (expected ${GUEST_EXECUTOR_SHA256})."

echo "==> Installing the guest executor artifact"
tar -xzf "${workdir}/guest-executor.tar.gz" -C "${workdir}"
binary="$(find "${workdir}" -type f -name 'tart-guest-agent' -perm +111 | head -n 1)"
[ -n "$binary" ] || fail "the guest executor archive did not contain an executable."
install -m 0755 "$binary" /usr/local/bin/tart-guest-agent

echo "==> Recording the installed executor revision"
sudo mkdir -p "$(dirname "$REVISION_FILE")"
printf 'name=%s\nversion=%s\nprotocol_version=%s\nartifact_sha256=%s\n' \
  "${GUEST_EXECUTOR_NAME:-guest-executor}" \
  "$GUEST_EXECUTOR_VERSION" \
  "$GUEST_EXECUTOR_PROTOCOL_VERSION" \
  "$GUEST_EXECUTOR_SHA256" | sudo tee "$REVISION_FILE" >/dev/null

echo "==> Registering the guest executor service"
# The RPC component provides the host command channel the operator's smoke
# checks use. The clipboard sharing component (--run-vdagent) stays off so the
# guest never shares the host clipboard, and the disk-resize component stays
# off so the published image keeps the disk layout the recipe declares. The
# service runs as a system daemon because the published image has no GUI
# session; the control plane never reaches this channel, it uses the image's
# HTTPS guest executor endpoint.
sudo tee "$PLIST_PATH" >/dev/null <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
    <dict>
        <key>Label</key>
        <string>org.paid.tart-guest-agent</string>
        <key>ProgramArguments</key>
        <array>
            <string>/usr/local/bin/tart-guest-agent</string>
            <string>--run-rpc</string>
        </array>
        <key>EnvironmentVariables</key>
        <dict>
            <key>PATH</key>
            <string>/bin:/usr/bin:/usr/sbin:/usr/local/bin</string>
        </dict>
        <key>RunAtLoad</key>
        <true/>
        <key>KeepAlive</key>
        <true/>
    </dict>
</plist>
PLIST
sudo chmod 0644 "$PLIST_PATH"
sudo launchctl bootstrap system "$PLIST_PATH"

echo "Guest executor ${GUEST_EXECUTOR_VERSION} installed (guest protocol version ${GUEST_EXECUTOR_PROTOCOL_VERSION})."
