# shellcheck shell=bash
# xcrun and simctl shim for the sim-lease pool (installed as bin/xcrun and
# bin/simctl). It refuses simctl calls that target a leased pool simulator
# from any process that does not hold that lease, and the ambiguous `booted`
# and `all` targets while any lease is live. Everything else is handed
# unchanged to the next xcrun on PATH.
#
# A lease is held by the process tree of `sim-lease run`: it exports
# SIM_LEASE_TOKEN, which matches the token in its lease record. This guards
# against mistakes (a stale UDID, a helper outside the lease), not against a
# determined caller: anything that calls the real xcrun or simctl by absolute
# path, or talks to CoreSimulator directly, is not seen here.
#
# One caller outside the lease is let through: the daemon of argent (the npm
# package @swmansion/argent, a simulator automation tool), on the UDID of the
# one running lease. See argent_allowed.
#
# The packaging puts a shebang, the marker line below, JQ=<path>, and
# sim-lease-protected.sh (PROTECTED_UDIDS, is_protected_udid) in front of
# this file. The marker lets the shim skip itself (and other copies of
# itself) when it looks for the real xcrun.
set -euo pipefail

GUARD_MARKER='# sim-lease-guard: shim for xcrun and simctl'
: "${JQ:=jq}"
GUARD_STATE_DIR=${SIM_LEASE_STATE_DIR:-/tmp/sim-lease}
GUARD_TOOL=${0##*/}
REAL_XCRUN=
LEASE_UDIDS=()
LEASE_NAMES=()
LEASE_PIDS=()
LEASE_TOKENS=()
LEASE_STARTED=()
LEASE_STATES=()
ARGENT_EXE=
ARGENT_SCRIPT=
# Argent's daemon: node running this script of the installed package.
ARGENT_DAEMON_SCRIPT='/node_modules/@swmansion/argent/dist/tool-server.cjs'

guard_log() {
  printf 'sim-lease-guard: %s\n' "$*" >&2
}

is_guard() {
  local magic='' line2=''
  IFS= read -r -n 2 magic <"$1" 2>/dev/null || true
  [[ $magic == '#!' ]] || return 1
  { IFS= read -r _ && IFS= read -r line2; } <"$1" 2>/dev/null || return 1
  [[ $line2 == "$GUARD_MARKER" ]]
}

find_real_xcrun() {
  local dir candidate
  local -a dirs
  IFS=: read -r -a dirs <<<"$PATH"
  for dir in "${dirs[@]}"; do
    candidate=${dir:-.}/xcrun
    [[ -f $candidate && -x $candidate ]] || continue
    is_guard "$candidate" && continue
    REAL_XCRUN=$candidate
    return 0
  done
  return 1
}

# Live leases of every pool prefix under the state directory. A record whose
# PID is gone is stale: sim-lease reclaims it, and it guards nothing.
load_leases() {
  local file udid name pid token started state
  for file in "$GUARD_STATE_DIR"/*/leases/*; do
    [[ -f $file && $file != *.tmp.* ]] || continue
    # A non-whitespace separator: read keeps empty fields in place.
    IFS=$'\x1f' read -r udid name pid token started state < <(
      "$JQ" -r '[.udid, .name, .pid, .token, .started, .state] | map(. // "" | tostring) | join("\u001f")' \
        "$file" 2>/dev/null
    ) || continue
    [[ $pid =~ ^[1-9][0-9]*$ ]] || continue
    kill -0 "$pid" 2>/dev/null || continue
    LEASE_UDIDS+=("$udid")
    LEASE_NAMES+=("$name")
    LEASE_PIDS+=("$pid")
    LEASE_TOKENS+=("$token")
    LEASE_STARTED+=("$started")
    LEASE_STATES+=("$state")
  done
  ((${#LEASE_UDIDS[@]} > 0))
}

# Recorded for the lease's release report and for later inspection.
record_refusal() {
  local token=$1 command=$2 now
  printf -v now '%(%Y-%m-%dT%H:%M:%S%z)T' -1
  printf '%s\t%s\tpid=%s ppid=%s\t%s\n' "$now" "$token" "$$" "$PPID" "$command" \
    >>"$GUARD_STATE_DIR/guard.log" 2>/dev/null || true
}

# A call on a leased sim let through for argent's daemon, logged for audits:
# the refusal format plus a fifth field (sim-lease counts only refusals).
record_allowance() {
  local token=$1 command=$2 now
  printf -v now '%(%Y-%m-%dT%H:%M:%S%z)T' -1
  printf '%s\t%s\tpid=%s ppid=%s\t%s\tallowed: argent daemon %s %s\n' "$now" "$token" "$$" "$PPID" \
    "$command" "$ARGENT_EXE" "$ARGENT_SCRIPT" >>"$GUARD_STATE_DIR/guard.log" 2>/dev/null || true
}

refuse_target() {
  local index=$1 subcommand=$2 target=$3
  record_refusal "${LEASE_TOKENS[index]}" "simctl $subcommand $target"
  guard_log "refusing 'simctl $subcommand $target': ${LEASE_NAMES[index]} (${LEASE_UDIDS[index]}) is leased to sim-lease PID ${LEASE_PIDS[index]} since ${LEASE_STARTED[index]:-unknown}, and this process does not hold that lease."
  guard_log "use a pool simulator only inside 'sim-lease run -- COMMAND', through the SIM_UDID it exports; a UDID saved by an earlier lease is stale."
  exit 77
}

refuse_ambiguous() {
  local subcommand=$1 target=$2
  record_refusal - "simctl $subcommand $target"
  guard_log "refusing 'simctl $subcommand $target': '$target' can resolve to a leased pool simulator while ${#LEASE_UDIDS[@]} sim-lease lease(s) are live."
  guard_log "name the simulator by UDID (inside 'sim-lease run', use SIM_UDID)."
  exit 77
}

# process_exe PID: the path of the executable file PID runs, with symlinks
# resolved (not its argv[0], which the process chooses).
process_exe() {
  local pid=$1 line
  if [[ -e /proc/$pid/exe ]]; then
    readlink "/proc/$pid/exe"
    return
  fi
  # macOS: the first text file lsof lists for a process is its executable.
  [[ -x /usr/sbin/lsof ]] || return 1
  while IFS= read -r line; do
    if [[ $line == n/* ]]; then
      printf '%s\n' "${line#n}"
      return 0
    fi
  done < <(/usr/sbin/lsof -a -p "$pid" -d txt -Fn 2>/dev/null)
  return 1
}

# process_script PID: the first argument of PID, an absolute path, with its
# directories resolved. On macOS it is read from pgrep, split on spaces: a
# path with spaces is not recognized.
process_script() {
  local pid=$1 script dir line
  local -a argv=()
  if [[ -r /proc/$pid/cmdline ]]; then
    mapfile -d '' -t argv <"/proc/$pid/cmdline"
  elif [[ -x /usr/bin/pgrep ]]; then
    # Not /bin/ps: it is setuid root, which some sandboxes do not run. -a:
    # pgrep leaves out its own ancestors otherwise, and PID is one of them.
    while IFS= read -r line; do
      if [[ ${line%% *} == "$pid" ]]; then
        read -r -a argv <<<"${line#* }"
        break
      fi
    done < <(/usr/bin/pgrep -alf . 2>/dev/null)
  else
    return 1
  fi
  script=${argv[1]:-}
  # A regular file, not a symlink to one; its directories are resolved.
  [[ $script == /* && -f $script && ! -L $script ]] || return 1
  dir=$(cd -P -- "${script%/*}" 2>/dev/null && pwd -P) || return 1
  printf '%s\n' "$dir/${script##*/}"
}

# caller_is_argent_daemon: the process that ran this shim is argent's daemon,
# by what it runs: an executable file named node (resolved, so a symlink named
# node does not count), whose first argument resolves to an existing file at
# argent's tool-server.cjs. Environment variables are not looked at: any
# process can set them. A process of this user can still pass on purpose (a
# copy of another program named node, or a node script that changes its
# process title), like any caller can bypass this shim on purpose.
caller_is_argent_daemon() {
  local exe script
  exe=$(process_exe "$PPID") || return 1
  [[ ${exe##*/} == node ]] || return 1
  script=$(process_script "$PPID") || return 1
  [[ $script == *"$ARGENT_DAEMON_SCRIPT" ]] || return 1
  ARGENT_EXE=$exe
  ARGENT_SCRIPT=$script
}

# argent_allowed INDEX SUBCOMMAND TARGET: argent's daemon may run SUBCOMMAND
# on TARGET, though it does not hold the lease. Argent starts one long-lived
# daemon that outlives the lease it was started in, so it carries an earlier
# lease's token (or none) while it serves the current lease. It gets in only
# when exactly one lease is live and running (not booting or releasing:
# sim-lease is cleaning the sim then), TARGET is that lease's UDID
# (not its name), and TARGET is not protected; never to erase or delete the
# sim. With several live leases the daemon cannot be tied to one of them, so
# every leased sim stays closed to it.
argent_allowed() {
  local index=$1 subcommand=$2 target=$3
  case $subcommand in
    erase | delete) return 1 ;;
  esac
  ((${#LEASE_UDIDS[@]} == 1)) || return 1
  [[ ${LEASE_STATES[index]} == running ]] || return 1
  [[ ${target^^} == "${LEASE_UDIDS[index]^^}" ]] || return 1
  is_protected_udid "$target" && return 1
  caller_is_argent_daemon
}

# check_simctl ARG...: the arguments after `simctl`.
check_simctl() {
  local -a args=("$@") targets=()
  local i=0 subcommand='' arg index all_targets=0
  while ((i < ${#args[@]})); do
    case ${args[i]} in
      --set | --profiles) i=$((i + 2)) ;;
      -*) i=$((i + 1)) ;;
      *)
        subcommand=${args[i]}
        i=$((i + 1))
        break
        ;;
    esac
  done
  case $subcommand in
    '' | list | help | create | runtime) return 0 ;;
    # These take several devices; every other subcommand takes one device
    # first, and later arguments belong to it (an app, a program, a setting).
    boot | shutdown | erase | delete | pbsync | pair) all_targets=1 ;;
  esac
  for arg in "${args[@]:i}"; do
    if [[ $arg == --udid=* ]]; then
      targets+=("${arg#--udid=}")
      continue
    fi
    [[ $arg == -* ]] && continue
    targets+=("$arg")
    ((all_targets)) || break
  done
  ((${#targets[@]} > 0)) || return 0
  load_leases || return 0

  for arg in "${targets[@]}"; do
    case ${arg,,} in
      booted | all) refuse_ambiguous "$subcommand" "$arg" ;;
    esac
    for index in "${!LEASE_UDIDS[@]}"; do
      # A lease made by a sim-lease without the guard has no token: its holder
      # cannot be told apart from anyone else, so it is not guarded.
      [[ -n ${LEASE_TOKENS[index]} ]] || continue
      if [[ ${arg^^} == "${LEASE_UDIDS[index]^^}" || $arg == "${LEASE_NAMES[index]}" ]]; then
        if [[ -z ${SIM_LEASE_TOKEN:-} || ${SIM_LEASE_TOKEN} != "${LEASE_TOKENS[index]}" ]]; then
          if argent_allowed "$index" "$subcommand" "$arg"; then
            record_allowance "${LEASE_TOKENS[index]}" "simctl $subcommand $arg"
            continue
          fi
          refuse_target "$index" "$subcommand" "$arg"
        fi
      fi
    done
  done
}

guard_main() {
  local -a args=("$@")
  local i=0 tool=''
  if ! find_real_xcrun; then
    guard_log "no xcrun found on PATH besides this guard"
    exit 127
  fi
  if [[ $GUARD_TOOL == simctl ]]; then
    check_simctl "$@"
    exec "$REAL_XCRUN" simctl "$@"
  fi
  # xcrun [OPTIONS] TOOL [ARG...]
  while ((i < ${#args[@]})); do
    case ${args[i]} in
      -sdk | --sdk | -toolchain | --toolchain) i=$((i + 2)) ;;
      -r | -run | --run)
        tool=${args[i + 1]:-}
        i=$((i + 2))
        break
        ;;
      -f | -find | --find) break ;;
      --)
        tool=${args[i + 1]:-}
        i=$((i + 2))
        break
        ;;
      -*) i=$((i + 1)) ;;
      *)
        tool=${args[i]}
        i=$((i + 1))
        break
        ;;
    esac
  done
  if [[ ${tool##*/} == simctl ]]; then
    check_simctl "${args[@]:i}"
  fi
  exec "$REAL_XCRUN" "$@"
}

guard_main "$@"
