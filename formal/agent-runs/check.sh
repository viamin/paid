#!/bin/sh
set -eu

cd "$(dirname "$0")"
: "${TLA2TOOLS:?Set TLA2TOOLS to the absolute path of tla2tools.jar}"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

check() {
  name=$1
  expected=$2
  log="$scratch/$name.log"
  result=0
  "${JAVA:-java}" -XX:+UseParallelGC -Xmx768m -cp "$TLA2TOOLS" tlc2.TLC \
    -noGenerateSpecTE -workers 2 -metadir "$scratch/$name" \
    -config "$name.cfg" AgentLifecycle.tla >"$log" 2>&1 || result=$?
  case "$expected" in
    pass) code=0; message="Model checking completed. No error has been found." ;;
    stall) code=13; message="Temporal property NoSilentStall was violated." ;;
    blocked) code=12; message="Invariant InboxActionable is violated." ;;
  esac
  if [ "$result" != "$code" ] || ! grep -Fq "$message" "$log"; then
    cat "$log" >&2
    exit 1
  fi
  printf '%s (%s) ' "$name" "$expected"
  grep -E '^[0-9]+ states generated,' "$log"
}

for name in Held Replacement MissingJob Capacity NoHost PausedPR Revoked; do
  check "$name" stall
done
for name in PausedOwner Exhausted; do
  check "$name" blocked
done
for name in Live AllOn AllOff Matrix; do
  check "$name" pass
done
