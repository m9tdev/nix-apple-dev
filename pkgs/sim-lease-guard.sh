# shellcheck shell=bash
# xcrun, simctl and xcodebuild shim for the sim-lease pool (installed as
# bin/xcrun, bin/simctl and bin/xcodebuild). It refuses simctl calls, and
# xcodebuild -destination specifiers, that target a leased pool simulator from
# any process that does not hold that lease, and the ambiguous `booted` and
# `all` simctl targets while any lease is live. It refuses every call that
# names a protected simulator (sim-lease-protected.sh), by UDID or by name,
# whatever the lease state, unless the call uses the protected device set
# (--set) from outside any lease. It refuses every use of the protected set
# from inside a lease. Everything else is handed unchanged to the next xcrun
# (or xcodebuild) on PATH.
#
# A lease is held by the process tree of `sim-lease run`: it exports
# SIM_LEASE_TOKEN, which matches the token in its lease record. This guards
# against mistakes (a stale UDID, a helper outside the lease), not against a
# determined caller: anything that calls the real xcrun, simctl or xcodebuild
# by absolute path (/usr/bin/xcrun), or talks to CoreSimulator directly, is
# not seen here.
#
# One caller outside the lease is let through: the daemon of argent (the npm
# package @swmansion/argent, a simulator automation tool), on the UDID of the
# running lease it works for. See argent_allowed.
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
REAL_XCODEBUILD=
LEASE_UDIDS=()
LEASE_NAMES=()
LEASE_PIDS=()
LEASE_TOKENS=()
LEASE_STARTED=()
LEASE_STATES=()
ARGENT_EXE=
ARGENT_SCRIPT=
ARGENT_CLIENT=
# The arguments after the device, for a subcommand that takes one device.
DEVICE_ARGS=()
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

# find_real_tool NAME: print the first NAME on PATH that is not this shim (or
# another copy of it).
find_real_tool() {
  local name=$1 dir candidate
  local -a dirs
  IFS=: read -r -a dirs <<<"$PATH"
  for dir in "${dirs[@]}"; do
    candidate=${dir:-.}/$name
    [[ -f $candidate && -x $candidate ]] || continue
    is_guard "$candidate" && continue
    printf '%s\n' "$candidate"
    return 0
  done
  return 1
}

find_real_xcrun() {
  REAL_XCRUN=$(find_real_tool xcrun)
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
    2>/dev/null >>"$GUARD_STATE_DIR/guard.log" || true
}

# A call on a leased sim let through for argent's daemon, logged for audits:
# the refusal format plus a fifth field (sim-lease counts only refusals),
# which names the client in the lease when that is what let it through.
record_allowance() {
  local token=$1 command=$2 now
  printf -v now '%(%Y-%m-%dT%H:%M:%S%z)T' -1
  local client=''
  [[ -z $ARGENT_CLIENT ]] || client=" for client PID $ARGENT_CLIENT in this lease"
  printf '%s\t%s\tpid=%s ppid=%s\t%s\tallowed: argent daemon %s %s%s\n' "$now" "$token" "$$" "$PPID" \
    "$command" "$ARGENT_EXE" "$ARGENT_SCRIPT" "$client" 2>/dev/null >>"$GUARD_STATE_DIR/guard.log" || true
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

# refuse_protected COMMAND TARGET: TARGET (a UDID or a name in COMMAND) is a
# protected simulator. Refused for everyone, lease holders included.
refuse_protected() {
  local command=$1 target=$2
  record_refusal - "$command"
  guard_log "refusing '$command': $target is a protected simulator (not a pool member); no simctl or xcodebuild call may name it on the default device set, and none may erase or delete it anywhere, inside or outside a lease."
  guard_log "use a pool simulator: 'sim-lease run [--device iphone|duo] -- COMMAND', through the SIM_UDID it exports. Protected simulators are used by hand, outside any lease, in their own device set (see the sim-lease documentation)."
  exit 77
}

# refuse_protected_set SUBCOMMAND: a leased command (one with a lease token)
# tried to change something in the protected device set. Its sims belong to
# no lease, and nothing run inside a lease may change them, whatever the
# target; a read-only listing is let through (sim-lease counts the set).
refuse_protected_set() {
  local subcommand=$1
  record_refusal "${SIM_LEASE_TOKEN:-}" "simctl --set (protected device set) $subcommand"
  guard_log "refusing 'simctl --set ... $subcommand': that is the protected device set, and a command inside a sim-lease lease must not change it."
  guard_log "inside 'sim-lease run', use the leased pool simulator through SIM_UDID; protected simulators are used by hand, outside any lease."
  exit 77
}

# refuse_protected_group SUBCOMMAND TARGET WHERE: erase or delete of a keyword
# target (all, booted, unavailable) that would reach a protected simulator in
# WHERE (the device set it names). Refused for everyone, lease or not.
refuse_protected_group() {
  local subcommand=$1 target=$2 where=$3
  record_refusal - "simctl $subcommand $target ($where)"
  guard_log "refusing 'simctl $subcommand $target': in $where, '$target' would $subcommand a protected simulator too."
  guard_log "name the simulator to $subcommand by UDID; protected simulators are never erased or deleted."
  exit 77
}

# keyword_reaches_protected KEYWORD OPTION...: in the device set that
# `simctl OPTION...` uses, KEYWORD (all, booted or unavailable) names a
# protected simulator: one is listed, booted, or unavailable. Also true when
# the set cannot be listed: the guard does not let a destructive keyword
# through unchecked.
keyword_reaches_protected() {
  local keyword=${1,,} json protected
  shift
  json=$("$REAL_XCRUN" simctl "$@" list devices --json 2>/dev/null) || return 0
  protected=$(printf '%s\n' "${PROTECTED_UDIDS[@]}" | "$JQ" -R 'ascii_upcase' | "$JQ" -sc .)
  # shellcheck disable=SC2016 # jq's own variables
  "$JQ" -e --arg k "$keyword" --argjson p "$protected" '
    any(.devices[]?[]?; (.udid | ascii_upcase) as $u | any($p[]; . == $u) and
      ($k == "all" or ($k == "booted" and .state == "Booted") or
        ($k == "unavailable" and .isAvailable == false)))' <<<"$json" >/dev/null 2>&1 || [[ $? -gt 1 ]]
}

# is_protected_target TARGET: TARGET names a protected simulator, by UDID (any
# case) or by name.
is_protected_target() {
  is_protected_udid "$1" || is_protected_name "$1"
}

# refuse_xcodebuild_target INDEX DESTINATION: the -destination names the sim
# of lease INDEX, and this process does not hold that lease.
refuse_xcodebuild_target() {
  local index=$1 destination=$2
  record_refusal "${LEASE_TOKENS[index]}" "xcodebuild -destination $destination"
  guard_log "refusing 'xcodebuild -destination $destination': ${LEASE_NAMES[index]} (${LEASE_UDIDS[index]}) is leased to sim-lease PID ${LEASE_PIDS[index]} since ${LEASE_STARTED[index]:-unknown}, and this process does not hold that lease."
  guard_log "build or test on a pool simulator only inside 'sim-lease run -- COMMAND', with -destination \"platform=iOS Simulator,id=\$SIM_UDID\"; a UDID saved by an earlier lease is stale."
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

# process_tree PID STOP: PID and its descendants, one per line, leaving out
# STOP and its own descendants.
process_tree() {
  local stop=$2
  local -a level=("$1") next=() found=()
  local -A children=()
  local stat pid ppid rest child
  printf '%s\n' "$1"
  if [[ -r /proc/$1/stat ]]; then
    # Linux: the parent of each process, from /proc/PID/stat (the command
    # name, in parentheses, may itself hold spaces and parentheses).
    for stat in /proc/[0-9]*/stat; do
      IFS= read -r rest 2>/dev/null <"$stat" || continue
      pid=${rest%% *}
      rest=${rest##*) }
      read -r _ ppid _ <<<"$rest"
      children[$ppid]+="$pid "
    done
    while ((${#level[@]} > 0)); do
      next=()
      for pid in "${level[@]}"; do
        # shellcheck disable=SC2206 # a list of PIDs
        found=(${children[$pid]:-})
        for child in "${found[@]}"; do
          [[ $child == "$stop" ]] || next+=("$child")
        done
      done
      ((${#next[@]} > 0)) && printf '%s\n' "${next[@]}"
      level=("${next[@]}")
    done
    return 0
  fi
  [[ -x /usr/bin/pgrep ]] || return 1
  while ((${#level[@]} > 0)); do
    # -a: BSD pgrep leaves out its own ancestors otherwise, and the lease's
    # command can be one of them (the daemon can be its child).
    mapfile -t found < <(IFS=,; /usr/bin/pgrep -a -P "${level[*]}" 2>/dev/null)
    next=()
    for pid in "${found[@]}"; do
      [[ $pid == "$stop" ]] || next+=("$pid")
    done
    ((${#next[@]} > 0)) && printf '%s\n' "${next[@]}"
    level=("${next[@]}")
  done
}

# tcp_sockets PID...: the listening and established TCP sockets of these
# processes, one per line: PID LISTEN LOCAL, or PID ESTABLISHED LOCAL REMOTE
# (addresses in the system's own notation, the same for both ends of a
# connection; the port comes last, after a colon).
tcp_sockets() {
  local pid fd link table near far state inode line current=''
  local -A owner=()
  if [[ -d /proc/$1/fd ]]; then
    for pid in "$@"; do
      for fd in /proc/"$pid"/fd/*; do
        link=$(readlink "$fd" 2>/dev/null) || continue
        [[ $link == 'socket:['*']' ]] || continue
        link=${link#socket:[}
        owner[${link%]}]=$pid
      done
    done
    ((${#owner[@]} > 0)) || return 0
    for table in /proc/net/tcp /proc/net/tcp6; do
      [[ -r $table ]] || continue
      # sl local_address rem_address st tx:rx tr:when retrnsmt uid timeout inode
      while read -r _ near far state _ _ _ _ _ inode _; do
        [[ -n ${owner[$inode]:-} ]] || continue
        case $state in
          0A) printf '%s LISTEN %s\n' "${owner[$inode]}" "$near" ;;
          01) printf '%s ESTABLISHED %s %s\n' "${owner[$inode]}" "$near" "$far" ;;
        esac
      done <"$table"
    done
    return 0
  fi
  # macOS: -F lists a p<PID> line, then an n line per socket: n<LOCAL> for a
  # listening one, n<LOCAL>-><REMOTE> for a connection.
  [[ -x /usr/sbin/lsof ]] || return 1
  while IFS= read -r line; do
    case $line in
      p*) current=${line#p} ;;
      n*'->'*)
        line=${line#n}
        printf '%s ESTABLISHED %s %s\n' "$current" "${line%%->*}" "${line#*->}"
        ;;
      n*) printf '%s LISTEN %s\n' "$current" "${line#n}" ;;
    esac
  done < <(IFS=,; /usr/sbin/lsof -nP -a -p "$*" -iTCP -sTCP:LISTEN,ESTABLISHED -Fpn 2>/dev/null)
}

# argent_serves_lease INDEX: argent's daemon ($PPID) is answering a request
# from inside that lease: a process of the lease (its sim-lease PID or a
# descendant, the daemon and its own descendants left out) has a connection
# open to one of the
# daemon's listening ports. Argent's command-line client and MCP server send
# each tool call to the daemon over HTTP on 127.0.0.1 and wait for the answer,
# so the connection stays open while the daemon runs simctl for it; it can
# also stay open a little longer, idle, for the next call (HTTP keep-alive).
# Connections the daemon opens itself (to Metro, to an app's debugger) do not
# count. Sets ARGENT_CLIENT to that process's PID.
argent_serves_lease() {
  local index=$1 pid kind near far row
  local -a tree=() daemon=()
  local -A ports=() daemon_ends=()
  mapfile -t daemon < <(tcp_sockets "$PPID")
  for row in "${daemon[@]}"; do
    read -r pid kind near far <<<"$row"
    if [[ $kind == LISTEN ]]; then
      ports[${near##*:}]=1
    fi
  done
  ((${#ports[@]} > 0)) || return 1
  for row in "${daemon[@]}"; do
    read -r pid kind near far <<<"$row"
    if [[ $kind == ESTABLISHED && -n ${ports[${near##*:}]:-} ]]; then
      daemon_ends["$far $near"]=1
    fi
  done
  ((${#daemon_ends[@]} > 0)) || return 1
  mapfile -t tree < <(process_tree "${LEASE_PIDS[index]}" "$PPID")
  ((${#tree[@]} > 0)) || return 1
  while read -r pid kind near far; do
    if [[ $kind == ESTABLISHED && -n ${daemon_ends["$near $far"]:-} ]]; then
      ARGENT_CLIENT=$pid
      return 0
    fi
  done < <(tcp_sockets "${tree[@]}")
  return 1
}

# argent_accessibility_call SUBCOMMAND: the call (with DEVICE_ARGS) is one of
# those behind argent's accessibility tree (describe): `spawn UDID defaults
# write com.apple.Accessibility FLAG -bool true` for its three flags, `spawn
# UDID defaults read com.apple.Accessibility KEY`, `spawn UDID launchctl list`,
# or `spawn UDID AX_SERVICE ARG...`, where AX_SERVICE is
# bin/darwin/ax-service or tvos-ax-service of the daemon's own argent package.
argent_accessibility_call() {
  local subcommand=$1 program dir
  [[ $subcommand == spawn ]] || return 1
  local -a call=("${DEVICE_ARGS[@]}")
  case "${call[*]}" in
    'defaults write com.apple.Accessibility AutomationEnabled -bool true' | \
      'defaults write com.apple.Accessibility AccessibilityEnabled -bool true' | \
      'defaults write com.apple.Accessibility ApplicationAccessibilityEnabled -bool true' | \
      'launchctl list')
      ((${#call[@]} == 6 || ${#call[@]} == 2)) && return 0
      ;;
  esac
  if ((${#call[@]} == 4)) && [[ ${call[0]} == defaults && ${call[1]} == read && ${call[2]} == com.apple.Accessibility ]]; then
    return 0
  fi
  program=${call[0]:-}
  case ${program##*/} in
    ax-service | tvos-ax-service) ;;
    *) return 1 ;;
  esac
  [[ $program == /* && -f $program && ! -L $program ]] || return 1
  dir=$(cd -P -- "${program%/*}" 2>/dev/null && pwd -P) || return 1
  [[ $dir == "${ARGENT_SCRIPT%/dist/tool-server.cjs}/bin/darwin" ]]
}

# argent_allowed INDEX SUBCOMMAND TARGET: argent's daemon may run SUBCOMMAND
# on TARGET, though it does not hold the lease. Argent starts long-lived
# daemons that outlive the lease they were started in and serve every session
# of this user, so a daemon carries an earlier lease's token (or none) while
# it works for the current lease. It gets in only when TARGET's lease is
# running (not booting or releasing: sim-lease is cleaning the sim then),
# TARGET is that lease's UDID (not its name), and TARGET is not protected;
# never to erase or delete the sim. On top of that, either the lease is the
# only live one, or the call is one of argent's accessibility calls and the
# daemon is answering a request from inside that lease (argent_serves_lease).
# A daemon working for one lease, or for a session outside any lease, does not
# reach another live lease's sim; while a client of the lease keeps an idle
# connection to the daemon, the daemon's accessibility calls for others can.
argent_allowed() {
  local index=$1 subcommand=$2 target=$3
  case $subcommand in
    erase | delete) return 1 ;;
  esac
  [[ ${LEASE_STATES[index]} == running ]] || return 1
  [[ ${target^^} == "${LEASE_UDIDS[index]^^}" ]] || return 1
  is_protected_udid "$target" && return 1
  caller_is_argent_daemon || return 1
  ((${#LEASE_UDIDS[@]} == 1)) && return 0
  argent_accessibility_call "$subcommand" || return 1
  argent_serves_lease "$index"
}

# check_simctl ARG...: the arguments after `simctl`.
check_simctl() {
  local -a args=("$@") targets=()
  local i=0 subcommand='' arg index all_targets=0 protected_set=0
  local -a set_paths=() options=()
  while ((i < ${#args[@]})); do
    case ${args[i]} in
      --set)
        set_paths+=("${args[i + 1]:-}")
        i=$((i + 2))
        ;;
      --set=*)
        set_paths+=("${args[i]#--set=}")
        i=$((i + 1))
        ;;
      --profiles) i=$((i + 2)) ;;
      -*) i=$((i + 1)) ;;
      *)
        options=("${args[@]:0:i}")
        subcommand=${args[i]}
        i=$((i + 1))
        break
        ;;
    esac
  done
  # Every --set counts, not only the one simctl would use.
  for arg in "${set_paths[@]}"; do
    if is_protected_set "$arg"; then
      protected_set=1
    fi
  done
  # Inside a lease, nothing but a read-only listing of the protected set.
  if ((protected_set)) && [[ -n ${SIM_LEASE_TOKEN:-} ]]; then
    case $subcommand in
      '' | list | help) ;;
      *) refuse_protected_set "$subcommand" ;;
    esac
  fi
  case $subcommand in
    '' | list | help | create | runtime) return 0 ;;
    # These take several devices; every other subcommand takes one device
    # first, and later arguments belong to it (an app, a program, a setting).
    boot | shutdown | erase | delete | pbsync | pair) all_targets=1 ;;
  esac
  for ((; i < ${#args[@]}; i++)); do
    arg=${args[i]}
    if [[ $arg == --udid=* ]]; then
      targets+=("${arg#--udid=}")
      continue
    fi
    [[ $arg == -* ]] && continue
    targets+=("$arg")
    if ((!all_targets)); then
      DEVICE_ARGS=("${args[@]:i+1}")
      break
    fi
  done
  ((${#targets[@]} > 0)) || return 0
  # Erase or delete of a keyword target, in any case, lease or not. On the
  # protected set it always reaches the protected sims. In any other set it
  # does while one of them is still there (before protect-migrate, or after
  # protect-undo) and the keyword names it.
  if [[ $subcommand == erase || $subcommand == delete ]]; then
    for arg in "${targets[@]}"; do
      case ${arg,,} in
        all | booted | unavailable)
          if ((protected_set)); then
            refuse_protected_group "$subcommand" "$arg" "the protected device set"
          elif keyword_reaches_protected "$arg" "${options[@]}"; then
            refuse_protected_group "$subcommand" "$arg" "this device set"
          fi
          ;;
      esac
    done
  fi
  # Protected sims first, whether or not any lease is live. On the protected
  # set (reached from outside a lease, above) people use them by hand, so
  # only erase and delete stay refused there: none is wiped by mistake.
  for arg in "${targets[@]}"; do
    is_protected_target "$arg" || continue
    if ((!protected_set)) || [[ $subcommand == erase || $subcommand == delete ]]; then
      refuse_protected "simctl $subcommand $arg" "$arg"
    fi
  done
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

# trim TEXT: TEXT without leading and trailing whitespace.
trim() {
  local text=$1
  text=${text#"${text%%[![:space:]]*}"}
  printf '%s' "${text%"${text##*[![:space:]]}"}"
}

# check_xcodebuild ARG...: the arguments after `xcodebuild`. Every
# -destination specifier (`-destination SPEC` or `-destination=SPEC`, also
# with `--`; SPEC a comma-separated list of KEY=VALUE, a value optionally in
# one pair of quotes) is checked by its id= and name= values: a protected sim
# is refused always, and a leased sim unless this process holds that lease.
# UDIDs match in any case; names match exactly, as simulator names are
# case-sensitive. Specifiers without a device (generic/platform=iOS) pass.
check_xcodebuild() {
  local -a args=("$@") specs=() fields=() ids=() names=()
  local i=0 spec field key value index
  while ((i < ${#args[@]})); do
    case ${args[i]} in
      -destination | --destination)
        specs+=("${args[i + 1]:-}")
        i=$((i + 2))
        ;;
      -destination=* | --destination=*)
        specs+=("${args[i]#*destination=}")
        i=$((i + 1))
        ;;
      *) i=$((i + 1)) ;;
    esac
  done
  ((${#specs[@]} > 0)) || return 0
  for spec in "${specs[@]}"; do
    IFS=, read -r -a fields <<<"$spec"
    for field in "${fields[@]}"; do
      [[ $field == *=* ]] || continue
      key=$(trim "${field%%=*}")
      value=$(trim "${field#*=}")
      # One pair of surrounding quotes, as in id="UDID" or name='NAME'.
      if ((${#value} >= 2)); then
        case $value in
          \"*\" | \'*\') value=$(trim "${value:1:${#value}-2}") ;;
        esac
      fi
      [[ -n $value ]] || continue
      case ${key,,} in
        id) ids+=("$value") ;;
        name) names+=("$value") ;;
      esac
    done
  done
  for value in "${ids[@]}"; do
    if is_protected_target "$value"; then
      refuse_protected "xcodebuild -destination id=$value" "$value"
    fi
  done
  for value in "${names[@]}"; do
    if is_protected_target "$value"; then
      refuse_protected "xcodebuild -destination name=$value" "$value"
    fi
  done
  load_leases || return 0
  for index in "${!LEASE_UDIDS[@]}"; do
    # A lease without a token cannot be told apart from its holder (see check_simctl).
    [[ -n ${LEASE_TOKENS[index]} ]] || continue
    [[ ${SIM_LEASE_TOKEN:-} != "${LEASE_TOKENS[index]}" ]] || continue
    for value in "${ids[@]}"; do
      if [[ ${value^^} == "${LEASE_UDIDS[index]^^}" ]]; then
        refuse_xcodebuild_target "$index" "id=$value"
      fi
    done
    for value in "${names[@]}"; do
      if [[ $value == "${LEASE_NAMES[index]}" ]]; then
        refuse_xcodebuild_target "$index" "name=$value"
      fi
    done
  done
  return 0
}

guard_main() {
  local -a args=("$@")
  local i=0 tool=''
  if [[ $GUARD_TOOL == xcodebuild ]]; then
    if ! REAL_XCODEBUILD=$(find_real_tool xcodebuild); then
      guard_log "no xcodebuild found on PATH besides this guard"
      exit 127
    fi
    check_xcodebuild "$@"
    exec "$REAL_XCODEBUILD" "$@"
  fi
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
  case ${tool##*/} in
    simctl) check_simctl "${args[@]:i}" ;;
    xcodebuild) check_xcodebuild "${args[@]:i}" ;;
  esac
  exec "$REAL_XCRUN" "$@"
}

guard_main "$@"
