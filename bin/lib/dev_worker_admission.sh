#!/usr/bin/env bash
# Standalone updater/controller transport. Original coprocess descriptors stay
# CLOEXEC: never duplicate them into descriptors inherited by restarted services.
# @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006

WORKER_ADMISSION_ACTIVE=0
WORKER_ADMISSION_STOPPING=0
WORKER_ADMISSION_COMPLETE=0
WORKER_ADMISSION_ALREADY_COMPLETE=0
WORKER_ADMISSION_CHILD_PID=""
WORKER_ADMISSION_CHILD_IDENTITY=""
WORKER_ADMISSION_READ_FD=""
WORKER_ADMISSION_WRITE_FD=""
WORKER_ADMISSION_COHORT=""
WORKER_ADMISSION_TARGET=""
WORKER_ADMISSION_DEADLINE=""
WORKER_ADMISSION_CONTEXT=""
WORKER_ADMISSION_READINESS_DIRECTORY="${TMPDIR:-/tmp}"
WORKER_ADMISSION_RECOVERY_COHORT="unchanged"
WORKER_ADMISSION_RECOVERY_PHASE="draining"

worker_admission_remaining() {
  python3 -c 'import sys,time; remaining=float(sys.argv[1])-time.monotonic(); assert remaining>0; print(remaining)' "$WORKER_ADMISSION_DEADLINE"
}

worker_admission_discover() {
  local budget="${1:-5}" target="${2:-}" status
  local -a arguments=(--workspace "$APP_ROOT")
  if [ -n "$target" ]; then
    arguments+=(--ready-target "$target" --readiness-directory "$WORKER_ADMISSION_READINESS_DIRECTORY")
  fi
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
  # The command word comes from the supervisor resolver's variable contract so
  # a shell that stubs the supervisor runner still resolves the PATH command.
  status="$(dev_supervisor_run_overmind timeout "$budget" "${DEV_SUPERVISOR_OVERMIND_COMMAND:-overmind}" status 2>/dev/null)" || return 1
  printf '%s\n' "$status" | timeout "$budget" python3 "$APP_ROOT/bin/lib/worker_admission_cohort.py" "${arguments[@]}"
}

worker_admission_status() {
  python3 -c '
import json,sys
value=json.loads(sys.argv[1])
if value.get("status") != sys.argv[2]:
    reason=value.get("reason") or ("unexpected status: " + str(value.get("status")))
    print("Worker admission: " + json.dumps(reason), file=sys.stderr)
    sys.exit(1)
' "$1" "$2"
}

worker_admission_command() {
  local command="$1" expected="$2" response
  printf '%s\n' "$command" >&"$WORKER_ADMISSION_WRITE_FD" || return 1
  IFS= read -r -t 5 response <&"$WORKER_ADMISSION_READ_FD" || return 1
  if ! worker_admission_status "$response" "$expected"; then
    log "Worker admission did not confirm ${expected}; admission requires explicit recovery."
    return 1
  fi
}

worker_admission_load_context() {
  WORKER_ADMISSION_CONTEXT="$(timeout 5 python3 "$APP_ROOT/bin/lib/worker_admission_cohort.py" --workspace "$APP_ROOT" --journal)" || return 1
  WORKER_ADMISSION_TARGET="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["target_revision"])' "$WORKER_ADMISSION_CONTEXT")" || return 1
  WORKER_ADMISSION_READINESS_DIRECTORY="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["readiness_directory"])' "$WORKER_ADMISSION_CONTEXT")" || return 1
}

worker_admission_markers() {
  python3 "$APP_ROOT/bin/lib/worker_admission_cohort.py" --workspace "$APP_ROOT" \
    --marker-roles "$1" --readiness-directory "$WORKER_ADMISSION_READINESS_DIRECTORY"
}

worker_admission_readiness_file() {
  local role="$1"
  if [ "$role" = default_both ]; then
    printf '%s/paid-worker-ready-temporal_worker' "$WORKER_ADMISSION_READINESS_DIRECTORY"
  else
    printf '%s/paid-worker-ready-temporal_worker-%s' "$WORKER_ADMISSION_READINESS_DIRECTORY" "$role"
  fi
}

worker_admission_recovery_cohort() {
  printf '%s\n' "$WORKER_ADMISSION_RECOVERY_COHORT"
}

worker_admission_recovery_phase() {
  printf '%s\n' "$WORKER_ADMISSION_RECOVERY_PHASE"
}

worker_admission_begin() {
  local target="$1" mode="${2:-drain}" stopped="${3:-}" budget identities entry markers response
  local -a arguments=(--workspace "$APP_ROOT" --target-revision "$target" --mode "$mode" --finish-handshake)
  [ "$WORKER_ADMISSION_ACTIVE" -eq 0 ] || return 0
  WORKER_ADMISSION_DEADLINE="$(python3 -c '
import math,sys,time
count=int(sys.argv[1]); interval=float(sys.argv[2]); budget=count*interval
if not (count>0 and interval>0 and math.isfinite(budget) and budget<=3600):
    raise SystemExit("Worker drain budget must be positive, finite, and at most one hour")
print(time.monotonic()+budget)
' "${WORKER_DRAIN_POLL_COUNT:-${DEV_UPDATE_WORKER_DRAIN_POLL_COUNT:-2700}}" \
    "${OVERMIND_POLL_INTERVAL:-${DEV_UPDATE_OVERMIND_POLL_INTERVAL:-1}}")" || return 1
  if [ "$mode" = recover ]; then
    worker_admission_load_context || return 1
    [ "$target" = "$WORKER_ADMISSION_TARGET" ] || return 1
  else
    [ -z "$stopped" ] || return 1
    WORKER_ADMISSION_TARGET="$target"
    WORKER_ADMISSION_READINESS_DIRECTORY="${TMPDIR:-/tmp}"
  fi
  budget="$(worker_admission_remaining)" || return 1
  if [ "$stopped" = stopped ]; then
    timeout 5 python3 "$APP_ROOT/bin/lib/worker_admission_cohort.py" --workspace "$APP_ROOT" --absent >/dev/null || return 1
    WORKER_ADMISSION_COHORT='{}'
    markers="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["roles"]))' "$WORKER_ADMISSION_CONTEXT")" || return 1
    arguments+=(--stopped)
  else
    [ -z "$stopped" ] || return 1
    WORKER_ADMISSION_COHORT="$(worker_admission_discover "$budget")" || {
      printf 'Worker discovery failed: %s\n' "$WORKER_ADMISSION_COHORT" >&2
      return 1
    }
    identities="$(python3 -c 'import json,sys; value=json.loads(sys.argv[1]); print("\n".join(role+"="+str(value[role]["pid"])+":"+str(value[role]["start_ticks"]) for role in ("agent","poll")))' "$WORKER_ADMISSION_COHORT")" || return 1
    while IFS= read -r entry; do
      arguments+=(--process "$entry")
    done <<< "$identities"
    markers="$(worker_admission_markers "$WORKER_ADMISSION_COHORT")" || return 1
  fi
  local role
  for role in agent poll default_both both; do
    arguments+=(--gate "$(worker_admission_readiness_file "$role")")
  done
  identities="$(python3 -c 'import json,sys; value=json.loads(sys.argv[1]); print("\n".join(role+"="+value[role] for role in ("agent","poll")))' "$markers")" || return 1
  while IFS= read -r entry; do
    arguments+=(--role "$entry")
  done <<< "$identities"
  budget="$(worker_admission_remaining)" || return 1
  arguments+=(--timeout "$budget")
  coproc WORKER_ADMISSION { exec python3 "$APP_ROOT/bin/lib/worker_admission.py" "${arguments[@]}"; }
  WORKER_ADMISSION_CHILD_PID="$WORKER_ADMISSION_PID"
  WORKER_ADMISSION_READ_FD="${WORKER_ADMISSION[0]}"
  WORKER_ADMISSION_WRITE_FD="${WORKER_ADMISSION[1]}"
  WORKER_ADMISSION_CHILD_IDENTITY="$(python3 "$APP_ROOT/bin/lib/worker_admission_cohort.py" --workspace "$APP_ROOT" --controller-identity "$WORKER_ADMISSION_CHILD_PID" --caller-pid "$$")" || return 1
  if ! IFS= read -r -t "$budget" response <&"$WORKER_ADMISSION_READ_FD"; then
    log "Worker admission acknowledgement was not observed within the original budget."
    return 1
  fi
  worker_admission_status "$response" acknowledged || return 1
  worker_admission_remaining >/dev/null || return 1
  WORKER_ADMISSION_ALREADY_COMPLETE="$(python3 -c 'import json,sys; print(int(json.loads(sys.argv[1]).get("completed",False)))' "$response")" || return 1
  WORKER_ADMISSION_RECOVERY_COHORT="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("cohort","unchanged"))' "$response")" || return 1
  WORKER_ADMISSION_RECOVERY_PHASE="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("update_phase","draining"))' "$response")" || return 1
  if [ "$mode" = recover ] && { [ "$WORKER_ADMISSION_RECOVERY_COHORT" != unchanged ] || [ "$WORKER_ADMISSION_RECOVERY_PHASE" != draining ]; }; then
    WORKER_ADMISSION_STOPPING=1
  fi
  WORKER_ADMISSION_COMPLETE="$WORKER_ADMISSION_ALREADY_COMPLETE"
  WORKER_ADMISSION_ACTIVE=1
  log "Both worker roles acknowledged the owned admission generation."
}

worker_admission_checkpoint() {
  local phase="$1"
  worker_admission_command "{\"action\":\"checkpoint\",\"phase\":\"${phase}\"}" checkpoint
}

worker_admission_before_stop() {
  local current
  [ "$WORKER_ADMISSION_ACTIVE" -eq 1 ] || return 0
  if [ "$WORKER_ADMISSION_ALREADY_COMPLETE" -eq 1 ]; then
    log "This admission generation already completed; another stop is not authorized."
    return 1
  fi
  current="$(worker_admission_discover)" || return 1
  if [ "$current" != "$WORKER_ADMISSION_COHORT" ]; then
    log "Supervisor-owned worker cohort changed before stop; deferring."
    return 1
  fi
  worker_admission_checkpoint stopping || return 1
  # A failed stop command may still have stopped a process. From this point,
  # EXIT must preserve the generation instead of assuming pre-stop abort safe.
  WORKER_ADMISSION_STOPPING=1
}

worker_admission_wait_originals() {
  local deadline="$1"
  while python3 -c 'import sys,time; sys.exit(0 if time.monotonic()<float(sys.argv[1]) else 1)' "$deadline"; do
    if printf '%s\n' "$WORKER_ADMISSION_COHORT" | python3 "$APP_ROOT/bin/lib/worker_admission_cohort.py" --workspace "$APP_ROOT" --originals-gone >/dev/null; then
      return 0
    fi
    local interval
    interval="$(python3 -c 'import sys,time; print(min(float(sys.argv[2]),max(0,float(sys.argv[1])-time.monotonic())))' "$deadline" "${OVERMIND_POLL_INTERVAL:-1}")" || return 1
    sleep "$interval"
  done
  log "Original worker exit was not verified within the existing stop budget; admission remains closed."
  return 1
}

worker_admission_resume() {
  local target="$1" current="" markers i
  [ "$WORKER_ADMISSION_ACTIVE" -eq 1 ] || return 0
  [ "$target" = "$WORKER_ADMISSION_TARGET" ] || return 1
  for ((i = 0; i < ${WORKER_ADOPTION_POLL_COUNT:-120}; i += 1)); do
    if current="$(worker_admission_discover 5 "$target")"; then
      break
    fi
    sleep "${OVERMIND_POLL_INTERVAL:-1}"
  done
  [ -n "$current" ] || return 1
  markers="$(worker_admission_markers "$current")" || return 1
  worker_admission_command "{\"action\":\"resume\",\"processes\":${current},\"roles\":${markers}}" resumed || return 1
  WORKER_ADMISSION_COMPLETE=1
  printf 'close\n' >&"$WORKER_ADMISSION_WRITE_FD" || true
  worker_admission_cleanup
  log "Target worker boots verified and owned admission generation resumed."
}

worker_admission_cleanup() {
  local result=$?
  if [ -z "$WORKER_ADMISSION_CHILD_PID" ]; then
    return "$result"
  fi
  if [ "$WORKER_ADMISSION_ACTIVE" -eq 1 ] && [ "$WORKER_ADMISSION_STOPPING" -eq 0 ] && [ "$WORKER_ADMISSION_COMPLETE" -eq 0 ]; then
    worker_admission_command abort aborted || true
    printf 'close\n' >&"$WORKER_ADMISSION_WRITE_FD" || true
  fi
  if [ -n "$WORKER_ADMISSION_WRITE_FD" ]; then
    exec {WORKER_ADMISSION_WRITE_FD}>&- || true
    WORKER_ADMISSION_WRITE_FD=""
  fi
  if [ -n "$WORKER_ADMISSION_READ_FD" ]; then
    exec {WORKER_ADMISSION_READ_FD}<&- || true
    WORKER_ADMISSION_READ_FD=""
  fi
  local reaped
  if [ -n "$WORKER_ADMISSION_CHILD_IDENTITY" ] && reaped="$(python3 "$APP_ROOT/bin/lib/worker_admission_cohort.py" --workspace "$APP_ROOT" --reap-controller "$WORKER_ADMISSION_CHILD_IDENTITY")"; then
    if python3 -c 'import json,sys; sys.exit(0 if json.loads(sys.argv[1]).get("wait_safe") else 1)' "$reaped"; then
      wait "$WORKER_ADMISSION_CHILD_PID" 2>/dev/null || true
    fi
  else
    log "Controller identity or exit is unknown; no numeric-PID signal was sent. Admission requires recovery."
  fi
  WORKER_ADMISSION_CHILD_PID=""
  WORKER_ADMISSION_CHILD_IDENTITY=""
  WORKER_ADMISSION_ACTIVE=0
  if [ "$WORKER_ADMISSION_STOPPING" -eq 1 ] && [ "$WORKER_ADMISSION_COMPLETE" -eq 0 ]; then
    log "Worker admission remains closed; recover this workspace and pinned target with bin/dev-update --recover."
  fi
  return "$result"
}
