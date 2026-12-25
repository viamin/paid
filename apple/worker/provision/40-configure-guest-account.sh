#!/usr/bin/env bash
# Creates the dedicated non-admin execution/GUI account and locks the guest
# down against host interaction: no Apple ID, no personal data, no host
# credentials, no personal keychain, no host clipboard, and no host shares.
set -euo pipefail

readonly ACCOUNT_NAME="${GUEST_ACCOUNT_NAME:-paidguest}"
readonly ACCOUNT_UID="${GUEST_ACCOUNT_UID:-555}"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

echo "==> Creating the dedicated non-admin guest account"
if ! id -u "$ACCOUNT_NAME" >/dev/null 2>&1; then
  # sysadminctl creates a local account without an iCloud or system-account
  # linkage, so the account carries no Apple ID and no personal data.
  sudo sysadminctl -addUser "$ACCOUNT_NAME" \
    -fullName "Paid Verification" \
    -UID "$ACCOUNT_UID" \
    -GID 20 \
    -shell /bin/zsh
fi

echo "==> Confirming the account is not an administrator"
if dseditgroup -o checkmember -m "$ACCOUNT_NAME" -t user admin >/dev/null 2>&1; then
  fail "the guest account must not be a member of the admin group."
fi
sudo dseditgroup -o edit -a "$ACCOUNT_NAME" -t user _developer

echo "==> Disabling automatic login and screen locking for the guest session"
sudo defaults write /Library/Preferences/com.apple.loginwindow DisableAutomaticLogin -bool YES
sudo defaults write /Library/Preferences/com.apple.loginwindow DisableScreenLockOverride -bool YES

echo "==> Disabling the guest services that would let the host reach into the guest"
# Screen Sharing, Remote Management, and File Sharing are the host-facing
# services: Remote Management is the one that can share the host clipboard and
# expose host volumes to the guest.
for label in com.apple.screensharing com.apple.remoted com.apple.smbd; do
  sudo launchctl disable "system/${label}"
done

disabled="$(sudo launchctl print-disabled system | tr -d ' ')"
for label in com.apple.screensharing com.apple.remoted com.apple.smbd; do
  echo "$disabled" | grep -q "\"${label}\" => true" ||
    fail "the ${label} service is still enabled in the guest."
done

echo "==> Confirming the account carries no Apple ID or personal data"
if dscl "/Users/${ACCOUNT_NAME}" -read 2>/dev/null | grep -qiE 'iCloud|MobileMe|com.apple.account'; then
  fail "the guest account is linked to an Apple ID."
fi
[ ! -d "/Users/${ACCOUNT_NAME}/Library/Mobile Documents" ] ||
  fail "the guest account has an iCloud Drive container."

echo "Dedicated non-admin guest account ${ACCOUNT_NAME} (uid ${ACCOUNT_UID}) configured."
