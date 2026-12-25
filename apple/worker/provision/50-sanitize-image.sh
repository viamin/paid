#!/usr/bin/env bash
# Removes project state, build output, credentials, and job secrets from the
# guest before the image is published. The script only removes the paths the
# build recipe declares; it never prunes shared caches or other images, and it
# never touches the recovery partition.
set -euo pipefail

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

echo "==> Disabling remote login in the published image"
# The published worker is reached through the guest executor, not through a
# host SSH session.
sudo systemsetup -setremotelogin off || true

echo "==> Removing the build host's credentials from the guest"
for home in /Users/*; do
  [ -d "$home" ] || continue
  sudo rm -rf "${home}/.ssh"
  sudo rm -f "${home}/.gitconfig"
  sudo rm -f "${home}/.netrc"
  sudo rm -rf "${home}/.aws"
  sudo rm -rf "${home}/.config/gh"
  sudo rm -f "${home}/.zsh_history"
  sudo rm -f "${home}/.bash_history"
  sudo rm -rf "${home}/Library/Developer/Xcode/DerivedData"
  sudo rm -rf "${home}/Library/Developer/Xcode/Archives"
  sudo rm -rf "${home}/Library/Caches/com.apple.dt.Xcode"
done

echo "==> Removing the paths the build recipe declares"
IFS=',' read -r -a forbidden_paths <<<"${SANITIZER_PATHS:-}"
for path in "${forbidden_paths[@]}"; do
  [ -n "$path" ] || continue
  sudo rm -rf "$path" 2>/dev/null || true
done

IFS=',' read -r -a forbidden_home_paths <<<"${SANITIZER_HOME_PATHS:-}"
for home in /Users/*; do
  [ -d "$home" ] || continue
  for path in "${forbidden_home_paths[@]}"; do
    [ -n "$path" ] || continue
    sudo rm -rf "${home}/${path}" 2>/dev/null || true
  done
done

echo "==> Removing transient build state"
sudo rm -rf /private/var/log/*
sudo rm -rf /private/tmp/paid-build
sudo rm -rf /tmp/paid-build

echo "==> Confirming the guest carries no project checkout or credential"
if find /Users -maxdepth 3 -name '.git' -type d 2>/dev/null | grep -q .; then
  fail "a project checkout is still present in the guest."
fi
if find /Users -maxdepth 3 \( -name 'id_rsa' -o -name 'credentials' -o -name '*.p12' \) 2>/dev/null | grep -q .; then
  fail "a credential file is still present in the guest."
fi

echo "Guest sanitized."
