#!/usr/bin/env bash

dev_supervisor_app_name() {
  basename "${APP_ROOT:-$PWD}"
}

dev_supervisor_log_dir() {
  echo "${DEV_SUPERVISOR_LOG_DIR:-log/dev-update}"
}

dev_supervisor_diagnostics_dir() {
  echo "$(dev_supervisor_log_dir)/diagnostics"
}

dev_supervisor_tmux_log() {
  echo "$(dev_supervisor_log_dir)/tmux.log"
}

dev_supervisor_overmind_log() {
  echo "$(dev_supervisor_log_dir)/overmind.log"
}

dev_supervisor_tmux_config() {
  echo "${DEV_SUPERVISOR_TMUX_CONFIG:-config/overmind.tmux.conf}"
}

dev_supervisor_tmux_socket_dir() {
  echo "${DEV_SUPERVISOR_TMUX_SOCKET_DIR:-/tmp/tmux-$(id -u)}"
}

dev_supervisor_tmux_startup_lock_path() {
  local app_root_hash
  app_root_hash="$(printf '%s' "${APP_ROOT:-$PWD}" | sha256sum | awk '{print $1}')"
  echo "/tmp/overmind-$(id -u)-${app_root_hash}.startup.lock"
}

# @spec RAILS-CONTROL-PLANE-016, RAILS-CONTROL-PLANE-017
dev_supervisor_acquire_tmux_startup_lock() {
  local lock_path
  lock_path="$(dev_supervisor_tmux_startup_lock_path)"

  # Keep this descriptor open until bin/dev exits. Its child Overmind startup
  # is therefore serialized with stale-socket cleanup for this workspace.
  exec {DEV_SUPERVISOR_TMUX_STARTUP_LOCK_FD}>"$lock_path"
  flock -n "$DEV_SUPERVISOR_TMUX_STARTUP_LOCK_FD"
}

dev_supervisor_prepare_logging() {
  mkdir -p "$(dev_supervisor_log_dir)" "$(dev_supervisor_diagnostics_dir)"
  touch "$(dev_supervisor_tmux_log)" "$(dev_supervisor_overmind_log)"
}

# The cleaned-environment contract for supervisor invocations: variables the
# Bundler session may set that must not leak into the supervisor tooling.
# Shared by dev_supervisor_run_clean and the setsid-based quit path in
# bin/dev-update, which builds its own env invocation but must not restate
# the list. Keep any new variable in both consumers by editing only here.
# @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
DEV_SUPERVISOR_CLEAN_ENV_ARGS=(
  -u BUNDLE_BIN_PATH
  -u BUNDLE_GEMFILE
  -u BUNDLER_SETUP
  -u BUNDLER_VERSION
  -u RUBYLIB
  -u RUBYOPT
  -u RUBYGEMS_GEMDEPS
)

dev_supervisor_run_clean() {
  env "${DEV_SUPERVISOR_CLEAN_ENV_ARGS[@]}" "$@"
}

# The supported Overmind installation is the RubyGems distribution bin/dev
# installs. RubyGems puts a generated Ruby launcher on PATH; before exec'ing
# the native CLI that launcher validates tmux with `system("which tmux")`,
# which prints the resolved tmux path on stdout ahead of the CLI's real
# output. The supervisor status contract requires the first status line to be
# the PROCESS/PID/STATUS header, so the normal supervisor invocation resolves
# the native payload the launcher wraps and runs it directly, preserving the
# launcher's argument passing, PATH (its prebuilt tmux directory first), Unix
# socket binding, exit status and errors without its stdout preamble. A
# command that is not the generated overmind launcher, or a gem whose payload
# cannot be resolved, keeps the existing PATH invocation.
# @spec DEVELOPMENT-ENVIRONMENT-UPDATE-027
# Set by dev_supervisor_resolve_overmind; every supervisor call site passes
# ${DEV_SUPERVISOR_OVERMIND_COMMAND:-overmind} as the executable word.
DEV_SUPERVISOR_OVERMIND_COMMAND=""
DEV_SUPERVISOR_OVERMIND_PATH_PREFIX=""

dev_supervisor_overmind_gem_launcher() {
  local launcher="${1:-}"
  [ -f "$launcher" ] || return 1
  grep -aq -e "Gem.activate_bin_path('overmind', 'overmind'" -e 'Gem.bin_path("overmind", "overmind"' "$launcher"
}

dev_supervisor_overmind_payload() {
  dev_supervisor_run_clean ruby -e '
    Gem.activate_bin_path("overmind", "overmind", ">= 0.a")
    spec = Gem.loaded_specs.fetch("overmind")
    payload = File.join(spec.full_gem_path, "libexec", "overmind")
    abort "overmind native payload is unavailable" unless File.file?(payload)
    print payload
    tmux = File.join(spec.full_gem_path, "libexec", "prebuilt-tmux", "bin", "tmux")
    print "\t", File.dirname(tmux) if File.file?(tmux)
  ' 2>/dev/null
}

dev_supervisor_resolve_overmind() {
  local launcher payload
  launcher="$(command -v overmind 2>/dev/null)" || return 0
  dev_supervisor_overmind_gem_launcher "$launcher" || return 0
  payload="$(dev_supervisor_overmind_payload)" || return 0
  [ -n "$payload" ] || return 0
  DEV_SUPERVISOR_OVERMIND_COMMAND="${payload%%$'\t'*}"
  if [ "$payload" = "${payload#*$'\t'}" ]; then
    DEV_SUPERVISOR_OVERMIND_PATH_PREFIX=""
  else
    DEV_SUPERVISOR_OVERMIND_PATH_PREFIX="${payload#*$'\t'}"
  fi
}

dev_supervisor_run_overmind() {
  if [ -n "${DEV_SUPERVISOR_OVERMIND_PATH_PREFIX:-}" ]; then
    dev_supervisor_run_clean env "PATH=${DEV_SUPERVISOR_OVERMIND_PATH_PREFIX}:${PATH}" "$@"
  else
    dev_supervisor_run_clean "$@"
  fi
}

dev_supervisor_overmind_status_output() {
  dev_supervisor_run_overmind "${DEV_SUPERVISOR_OVERMIND_COMMAND:-overmind}" status 2>&1
}

# A failed `overmind status` is an unavailable control channel, not proof that
# the Unix endpoint is stale. Probe the endpoint directly before considering
# cleanup: only a refused connection or a vanished path establishes that no
# listener owns it. Other errors stay unavailable so callers preserve it.
# @spec RAILS-CONTROL-PLANE-055
dev_supervisor_overmind_socket_has_no_listener() {
  dev_supervisor_run_clean ruby -rsocket -e '
    begin
      UNIXSocket.new(ARGV.fetch(0)).close
    rescue Errno::ECONNREFUSED, Errno::ENOENT
      exit 0
    rescue SystemCallError
      exit 1
    end
    exit 1
  ' "${1:-${OVERMIND_SOCKET:-}}"
}

# Return a durable identity for the directory entry currently named by a
# socket. Callers compare it immediately before unlinking so a socket replaced
# during an uncertain control failure is retained for the next investigation.
dev_supervisor_socket_identity() {
  stat -Lc '%d:%i:%z:%s' "$1" 2>/dev/null
}

# Unlink only an endpoint independently verified to have no listener and no
# same-workspace tmux owner. A CLI failure alone never reaches this function.
# The identity check prevents this cleanup path from deleting a replacement.
# @spec RAILS-CONTROL-PLANE-055
dev_supervisor_remove_verified_stale_overmind_socket() {
  local socket="${1:-${OVERMIND_SOCKET:-}}"
  local identity

  [ -S "$socket" ] || return 1
  identity="$(dev_supervisor_socket_identity "$socket")" || return 1
  dev_supervisor_overmind_socket_has_no_listener "$socket" || return 1
  dev_supervisor_tmux_has_existing_session && return 1
  [ "$(dev_supervisor_socket_identity "$socket")" = "$identity" ] || return 1

  rm -f -- "$socket"
}

dev_supervisor_overmind_has_dead_processes() {
  local output="$1"
  printf '%s\n' "$output" | awk 'NR > 1 { print $3 }' | grep -qx 'dead'
}

# Whether `overmind status` output matches its real PROCESS/PID/STATUS
# grammar (header row, then one row per process with a numeric PID and a
# running/dead STATUS). A zero exit status only proves the command ran, not
# that its output parsed as status rows — unparseable text must not be
# treated as proof that no row names a Temporal worker process.
# @spec TEMPORAL-ORCHESTRATION-019
dev_supervisor_overmind_status_well_formed() {
  local output="$1"
  printf '%s\n' "$output" | awk '
    BEGIN { valid = 1 }
    NR == 1 && $0 ~ /^\/([^[:space:]\/]+\/)*tmux$/ { next }
    !header {
      header = 1
      if (NF != 3 || $1 != "PROCESS" || $2 != "PID" || $3 != "STATUS") valid = 0
      next
    }
    NF == 0 { next }
    {
      rows += 1
      if (NF != 3 || $2 !~ /^[0-9]+$/ || ($3 != "running" && $3 != "dead")) valid = 0
    }
    END { exit(header && valid && rows > 0 ? 0 : 1) }
  '
}

dev_supervisor_log_line() {
  local file="$1"
  shift
  printf '[dev-supervisor] %s %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S UTC')" "$*" >> "$file"
}

dev_supervisor_command_exists() {
  command -v "$1" >/dev/null 2>&1
}

dev_supervisor_tty() {
  tty 2>/dev/null || echo "not-a-tty"
}

dev_supervisor_append_shell_context() {
  local file="$1"

  {
    printf '== shell context ==\n'
    printf 'pid=%s\n' "$$"
    printf 'ppid=%s\n' "$PPID"
    printf 'pwd=%s\n' "$PWD"
    printf 'tty=%s\n' "$(dev_supervisor_tty)"
    printf 'term=%s\n' "${TERM:-}"
    printf 'shell=%s\n' "${SHELL:-}"
    printf 'tmux=%s\n' "${TMUX:-}"
    printf 'overmind_socket=%s\n' "${OVERMIND_SOCKET:-}"
    printf '\n'
  } >> "$file"

  dev_supervisor_append_command "$file" "process self" \
    sh -c "ps -o pid=,ppid=,pgid=,sid=,tpgid=,tty=,stat=,etime=,command= -p $$ ${PPID:+-p $PPID} 2>&1"
  # pstree -aps loads the full process table in this container (~1.5s even
  # with a pid argument), which dominates diagnostic runtime. In fast-mode
  # (set by the bin/dev spec suite) skip straight to the cheaper ps -ef path
  # so tests do not accumulate seconds per snapshot.
  if [ "${DEV_SUPERVISOR_FAST_DIAGNOSTICS:-0}" = "1" ]; then
    dev_supervisor_append_command "$file" "process tree" \
      sh -c "ps -ef 2>&1"
  else
    dev_supervisor_append_command "$file" "process tree" \
      sh -c "pstree -aps $$ 2>&1 || ps -ef 2>&1"
  fi
  dev_supervisor_append_command "$file" "selected env" \
    sh -c "env | sort | grep -E '^(TERM|TMUX|OVERMIND_SOCKET|OVERMIND_AUTO_RESTART|GOOD_JOB_DEV_MAX_THREADS|GOOD_JOB_MAX_THREADS|GOOD_JOB_EXECUTION_MODE|PATH|SHELL|STARTUP_CLEANUP_GRACE_PERIOD|SKIP_DEV_CLEANUP)=' 2>&1 || true"
  dev_supervisor_append_command "$file" "tty settings" \
    sh -c "stty -a < /dev/tty 2>&1 || true"
}

dev_supervisor_append_command() {
  local file="$1"
  local label="$2"
  shift 2

  {
    printf '== %s ==\n' "$label"
    "$@" 2>&1 || true
    printf '\n'
  } >> "$file"
}

dev_supervisor_append_tmux_details() {
  local file="$1"
  local socket
  local panes

  while IFS= read -r socket; do
    [ -n "$socket" ] || continue

    {
      printf '== tmux socket details: %s ==\n' "$socket"
      tmux -S "$socket" display-message -p \
        'session=#{session_name} attached=#{session_attached} windows=#{session_windows} created=#{session_created_string}' 2>&1 || true
      printf '\n'
    } >> "$file"

    panes="$(tmux -S "$socket" list-panes -a -F \
      '#{session_name}|#{window_name}|#{pane_index}|#{pane_id}|#{pane_pid}|#{pane_dead}|#{pane_current_command}|#{pane_start_command}|#{pane_current_path}' 2>&1 || true)"

    {
      printf '== tmux panes: %s ==\n' "$socket"
      printf '%s\n' "$panes"
      printf '\n'
    } >> "$file"

    while IFS='|' read -r session_name window_name pane_index pane_id pane_pid pane_dead pane_current_command _pane_start_command _pane_current_path; do
      [ -n "${pane_id:-}" ] || continue
      [ "${pane_id#%}" != "$pane_id" ] || continue

      {
        printf '== tmux pane capture: %s %s:%s.%s pid=%s dead=%s cmd=%s ==\n' \
          "$socket" "$session_name" "$window_name" "$pane_index" "$pane_pid" "$pane_dead" "$pane_current_command"
        tmux -S "$socket" capture-pane -p -t "$pane_id" -S -200 2>&1 || true
        printf '\n'
      } >> "$file"
    done <<< "$panes"
  done < <(dev_supervisor_tmux_sockets)
}

dev_supervisor_snapshot_state() {
  dev_supervisor_prepare_logging

  local label="${1:-snapshot}"
  local timestamp
  timestamp="$(date -u '+%Y%m%dT%H%M%SZ')"

  local file
  file="$(dev_supervisor_diagnostics_dir)/${timestamp}-${label}.log"

  {
    printf 'timestamp=%s\n' "$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    printf 'cwd=%s\n' "$PWD"
    printf 'app_root=%s\n' "${APP_ROOT:-$PWD}"
    printf 'overmind_socket=%s\n' "${OVERMIND_SOCKET:-.overmind.sock}"
    printf 'tmux_socket_dir=%s\n' "$(dev_supervisor_tmux_socket_dir)"
    printf 'tmux_config=%s\n\n' "$(dev_supervisor_tmux_config)"
  } >> "$file"

  dev_supervisor_append_shell_context "$file"
  dev_supervisor_append_command "$file" "overmind status" dev_supervisor_run_overmind "${DEV_SUPERVISOR_OVERMIND_COMMAND:-overmind}" status
  dev_supervisor_append_command "$file" "tmux sockets" sh -c "ls -la '$(dev_supervisor_tmux_socket_dir)' 2>/dev/null"
  dev_supervisor_append_command "$file" "overmind socket" sh -c "ls -la '${OVERMIND_SOCKET:-.overmind.sock}' 2>/dev/null"
  dev_supervisor_append_command "$file" "tmux sessions" sh -c "for socket in '$(dev_supervisor_tmux_socket_dir)'/overmind-$(dev_supervisor_app_name)-*; do [ -S \"\$socket\" ] || continue; echo \"-- \$socket --\"; tmux -S \"\$socket\" ls 2>&1 || true; done"
  dev_supervisor_append_tmux_details "$file"
  dev_supervisor_append_command "$file" "processes" sh -c "if command -v rg >/dev/null 2>&1; then ps -ef | rg 'overmind|tmux|bin/dev|bin/rails server|bin/jobs|bin/temporal_worker|yarn build --watch|build:css --watch|esbuild' -S; else ps -ef | grep -E 'overmind|tmux|bin/dev|bin/rails server|bin/jobs|bin/temporal_worker|yarn build --watch|build:css --watch|esbuild' | grep -v grep; fi 2>&1 || true"
  dev_supervisor_append_command "$file" "memory summary" sh -c "free -h 2>&1 || true"
  dev_supervisor_append_command "$file" "top rss processes" sh -c "ps -eo pid=,ppid=,etime=,stat=,rss=,vsz=,command= --sort=-rss | head -30 2>&1 || true"
  dev_supervisor_append_command "$file" "cgroup memory" sh -c "for path in /sys/fs/cgroup/memory.current /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory.peak /sys/fs/cgroup/memory.events /sys/fs/cgroup/memory.swap.current /sys/fs/cgroup/memory.swap.max; do [ -e \"\$path\" ] || continue; echo \"-- \$path --\"; cat \"\$path\"; done 2>&1 || true"
  dev_supervisor_append_command "$file" "overmind temp files" sh -c "ls -la /tmp/overmind-* 2>/dev/null || true"

  dev_supervisor_log_line "$(dev_supervisor_tmux_log)" "Wrote diagnostics snapshot to $file"
}

dev_supervisor_cleanup_stale_tmux_sockets() {
  dev_supervisor_prepare_logging

  local socket_dir
  local sessions
  socket_dir="$(dev_supervisor_tmux_socket_dir)"

  [ -d "$socket_dir" ] || return 0

  local socket
  local found=0
  for socket in "$socket_dir"/overmind-"$(dev_supervisor_app_name)"-*; do
    [ -S "$socket" ] || continue
    found=1

    if ! dev_supervisor_tmux_socket_old_enough "$socket"; then
      continue
    fi

    if sessions="$(tmux -S "$socket" ls 2>> "$(dev_supervisor_tmux_log)")"; then
      if [ -n "$sessions" ]; then
        dev_supervisor_log_line "$(dev_supervisor_tmux_log)" "Keeping active tmux socket $socket"
        continue
      fi
      # An empty server is still alive. Stop it before removing its socket.
      if ! tmux -S "$socket" kill-server >> "$(dev_supervisor_tmux_log)" 2>&1; then
        dev_supervisor_log_line "$(dev_supervisor_tmux_log)" "Could not stop empty tmux server $socket"
        continue
      fi
      # kill-server removes its own socket; do not unlink a replacement socket.
      continue
    fi

    dev_supervisor_log_line "$(dev_supervisor_tmux_log)" "Removing stale tmux socket $socket"
    rm -f "$socket"
  done

  if [ "$found" -eq 0 ]; then
    dev_supervisor_log_line "$(dev_supervisor_tmux_log)" "No overmind tmux sockets found in $socket_dir"
  fi
}

dev_supervisor_tmux_socket_old_enough() {
  local modified_at
  modified_at="$(stat -c %Y "$1" 2>/dev/null)" || return 1
  [ $(( $(date +%s) - modified_at )) -ge 60 ]
}

dev_supervisor_cleanup_stale_overmind_tmp_dirs() {
  dev_supervisor_prepare_logging

  local app
  app="$(dev_supervisor_app_name)"
  local socket_dir
  socket_dir="$(dev_supervisor_tmux_socket_dir)"

  local dir
  local found=0
  for dir in /tmp/overmind-"${app}"-*; do
    [ -d "$dir" ] || continue
    found=1

    local suffix="${dir##*/overmind-"${app}"-}"
    local socket="${socket_dir}/overmind-${app}-${suffix}"
    if [ -S "$socket" ] && tmux -S "$socket" ls >/dev/null 2>&1; then
      dev_supervisor_log_line "$(dev_supervisor_overmind_log)" "Keeping active overmind tmp dir $dir"
      continue
    fi

    dev_supervisor_log_line "$(dev_supervisor_overmind_log)" "Removing stale overmind tmp dir $dir"
    rm -rf "$dir"
  done

  if [ "$found" -eq 0 ]; then
    dev_supervisor_log_line "$(dev_supervisor_overmind_log)" "No overmind tmp dirs found in /tmp"
  fi
}

dev_supervisor_tmux_sockets() {
  local socket_dir
  socket_dir="$(dev_supervisor_tmux_socket_dir)"

  [ -d "$socket_dir" ] || return 0

  local socket
  for socket in "$socket_dir"/overmind-"$(dev_supervisor_app_name)"-*; do
    [ -S "$socket" ] || continue
    printf '%s\n' "$socket"
  done
}

dev_supervisor_tmux_has_dead_panes() {
  local socket
  local output
  local sessions
  local failed=0
  local responsive=0

  while IFS= read -r socket; do
    [ -n "$socket" ] || continue

    if ! sessions="$(tmux -S "$socket" ls 2>> "$(dev_supervisor_tmux_log)")"; then
      failed=1
      continue
    fi
    responsive=1
    if [ -z "$sessions" ]; then
      continue
    fi

    if ! output="$(tmux -S "$socket" list-panes -a -F '#{pane_dead} #{session_name}:#{window_name}.#{pane_index} #{pane_current_command}' 2>> "$(dev_supervisor_tmux_log)")"; then
      dev_supervisor_log_line "$(dev_supervisor_tmux_log)" "Treating tmux socket $socket as unhealthy because list-panes failed"
      return 0
    fi

    if printf '%s\n' "$output" | grep -q '^1 '; then
      dev_supervisor_log_line "$(dev_supervisor_tmux_log)" "Detected dead tmux panes on $socket"
      printf '%s\n' "$output" >> "$(dev_supervisor_tmux_log)"
      return 0
    fi
  done < <(dev_supervisor_tmux_sockets)

  if [ "$failed" -eq 1 ] && [ "$responsive" -eq 0 ]; then
    dev_supervisor_log_line "$(dev_supervisor_tmux_log)" "Treating tmux session as unhealthy because no socket responds"
    return 0
  fi
  return 1
}

dev_supervisor_tmux_has_existing_session() {
  local socket sessions paths path
  while IFS= read -r socket; do
    [ -n "$socket" ] || continue
    if sessions="$(tmux -S "$socket" ls 2>> "$(dev_supervisor_tmux_log)")" && [ -n "$sessions" ]; then
      # Sockets are shared across worktrees with the same app name.
      if ! paths="$(tmux -S "$socket" list-panes -a -F '#{pane_current_path}' 2>> "$(dev_supervisor_tmux_log)")"; then
        return 0
      fi
      while IFS= read -r path; do
        if [ "$path" = "$APP_ROOT" ]; then
          return 0
        fi
      done <<< "$paths"
      continue
    fi
  done < <(dev_supervisor_tmux_sockets)
  return 1
}

# Records the exact tmux sessions whose panes belong to this workspace. The
# app-name socket prefix narrows the search to Overmind servers for this app;
# the pane path keeps sibling worktrees on the shared tmux server untouched.
DEV_SUPERVISOR_WORKSPACE_TMUX_IDENTITIES=""

dev_supervisor_workspace_tmux_identities() {
  printf '%s\n' "${DEV_SUPERVISOR_WORKSPACE_TMUX_IDENTITIES:-${1:-}}"
}

# @spec RAILS-CONTROL-PLANE-019
dev_supervisor_workspace_tmux_sessions() {
  local socket panes session_name pane_path

  while IFS= read -r socket; do
    [ -n "$socket" ] || continue
    if ! panes="$(LC_ALL=C tmux -S "$socket" list-panes -a -F '#{session_name}|#{pane_current_path}' 2>&1)"; then
      printf '%s\n' "$panes" >> "$(dev_supervisor_tmux_log)"
      # A server can exit between enumeration and inspection, leaving its
      # socket behind or removing it. Do not mistake permission/protocol
      # errors for proof that the server is gone.
      case "$panes" in
        "no server running on $socket"|"error connecting to $socket (No such file or directory)")
          continue
          ;;
      esac
      printf '%s|<uninspectable>\n' "$socket"
      return 1
    fi

    while IFS='|' read -r session_name pane_path; do
      [ "$pane_path" = "$APP_ROOT" ] || continue
      printf '%s|%s\n' "$socket" "$session_name"
    done <<< "$panes"
  done < <(dev_supervisor_tmux_sockets)
}

# Lists the Overmind window names of same-workspace tmux panes so the updater
# can tell whether an orphaned (socket-less) supervisor session still hosts
# worker_poll/worker_agent Temporal workers. Overmind names each tmux window
# after its Procfile process, so the window name identifies the process. A
# server that cannot be inspected emits no window name and is skipped here:
# enumeration never force-kills, and an uninspectable orphaned session is
# failed before setup by the stop path's own guard (RAILS-CONTROL-PLANE-019),
# not silently assumed to hold workers.
# @spec TEMPORAL-ORCHESTRATION-019
dev_supervisor_workspace_tmux_window_names() {
  local socket panes window_name pane_path

  while IFS= read -r socket; do
    [ -n "$socket" ] || continue
    if ! panes="$(LC_ALL=C tmux -S "$socket" list-panes -a -F '#{pane_current_path}|#{window_name}' 2>&1)"; then
      printf '%s\n' "$panes" >> "$(dev_supervisor_tmux_log)"
      continue
    fi

    while IFS='|' read -r pane_path window_name; do
      [ "$pane_path" = "$APP_ROOT" ] || continue
      printf '%s\n' "$window_name"
    done <<< "$panes"
  done < <(dev_supervisor_tmux_sockets)
}

# @spec RAILS-CONTROL-PLANE-019
dev_supervisor_stop_workspace_tmux_sessions() {
  local identities remaining socket session_name

  if ! identities="$(dev_supervisor_workspace_tmux_sessions)"; then
    DEV_SUPERVISOR_WORKSPACE_TMUX_IDENTITIES="$identities"
    return 1
  fi
  identities="$(printf '%s\n' "$identities" | sed '/^$/d' | sort -u)"
  DEV_SUPERVISOR_WORKSPACE_TMUX_IDENTITIES="$identities"
  [ -n "$identities" ] || return 0

  while IFS='|' read -r socket session_name; do
    dev_supervisor_log_line "$(dev_supervisor_tmux_log)" \
      "Stopping orphaned workspace tmux session socket=$socket session=$session_name"
    if ! tmux -S "$socket" kill-session -t "$session_name" >> "$(dev_supervisor_tmux_log)" 2>&1; then
      return 1
    fi
  done <<< "$identities"

  if remaining="$(dev_supervisor_workspace_tmux_sessions)"; then
    remaining="$(printf '%s\n' "$remaining" | sed '/^$/d' | sort -u)"
    [ -z "$remaining" ]
  else
    return 1
  fi
}

# @spec RAILS-CONTROL-PLANE-015
dev_supervisor_log_memory_sample() {
  local puma_rss_kb temporal_rss_kb host_available_kb cgroup_current_bytes cgroup_max_bytes cgroup_oom_kills
  read -r puma_rss_kb temporal_rss_kb < <(
    ps -eo comm=,rss=,args= | awk '
      $1 == "ruby" && /puma .*\[paid\]/ { puma += $2 }
      $1 == "ruby" {
        for (i = 3; i <= NF; i++) {
          if ($i ~ /(^|\/)bin\/temporal_worker$/) { temporal += $2; break }
        }
      }
      END { printf "%d %d\n", puma, temporal }
    '
  )
  host_available_kb="$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null)"
  cgroup_current_bytes="$(cat /sys/fs/cgroup/memory.current 2>/dev/null)"
  cgroup_max_bytes="$(cat /sys/fs/cgroup/memory.max 2>/dev/null)"
  cgroup_oom_kills="$(awk '$1 == "oom_kill" { print $2 }' /sys/fs/cgroup/memory.events 2>/dev/null)"
  dev_supervisor_log_line "$(dev_supervisor_overmind_log)" \
    "memory_sample puma_rss_kb=${puma_rss_kb:-0} temporal_rss_kb=${temporal_rss_kb:-0} host_available_kb=${host_available_kb:-unknown} cgroup_current_bytes=${cgroup_current_bytes:-unknown} cgroup_max_bytes=${cgroup_max_bytes:-unknown} cgroup_oom_kills=${cgroup_oom_kills:-unknown}"
}

dev_supervisor_monitor_overmind() {
  local parent_pid="$1"
  local label_prefix="${2:-bin-dev-monitor}"
  local interval="${DEV_SUPERVISOR_MONITOR_INTERVAL:-2}"
  local started=0
  local status_output
  local poll_count=0

  while kill -0 "$parent_pid" >/dev/null 2>&1; do
    if (( poll_count % 5 == 0 )); then
      dev_supervisor_log_memory_sample
    fi
    poll_count=$((poll_count + 1))

    if [ -S "${OVERMIND_SOCKET:-}" ]; then
      started=1
    fi

    if [ "$started" -eq 1 ]; then
      if ! status_output="$(dev_supervisor_overmind_status_output)"; then
        dev_supervisor_log_line "$(dev_supervisor_overmind_log)" \
          "${label_prefix} detected unhealthy overmind status: ${status_output//$'\n'/ | }"
        dev_supervisor_snapshot_state "${label_prefix}-status-failed"
        return 0
      fi

      if dev_supervisor_tmux_has_dead_panes; then
        dev_supervisor_log_line "$(dev_supervisor_overmind_log)" \
          "${label_prefix} detected dead tmux panes"
        dev_supervisor_snapshot_state "${label_prefix}-dead-pane"
        return 0
      fi
    fi

    sleep "$interval"
  done
}
