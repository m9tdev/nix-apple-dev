# shellcheck shell=bash
# Known non-pool devices, shared by sim-lease and its xcrun/simctl/xcodebuild
# guard (the packaging puts this file in front of both). sim-lease never acts
# on them as pool sims: only protect-migrate and protect-undo move them between
# device sets, and init --clone-from copies one's data into a new pool sim. The
# guard refuses every call that names one, whatever the lease state, except a
# call on the protected set (--set) from outside any lease that does not erase
# or delete one: that is how people use them by hand. It refuses every change
# to the protected set from a leased command. This list is additive: an
# environment variable can protect more UDIDs, but cannot remove a built-in
# protection.
PROTECTED_UDIDS=(
  "EDD04C40-B5A6-4135-A2BB-19444D4E00B4" # GBO Wallet VM-test
  "E1C0D127-94F5-4FF6-B9D8-400507B67947" # iPhone Duo base sim (not a pool member)
)
# The names of the built-in protected sims: simctl and xcodebuild also accept
# a device by name. Pool members are named PREFIX{iphone,duo}-N, never these.
PROTECTED_NAMES=(
  "GBO Wallet VM-test"
  "iPhone Duo"
)
PROTECTED_EXTRA=${SIM_LEASE_PROTECTED_UDIDS:-}
if [[ -n $PROTECTED_EXTRA ]]; then
  read -r -a EXTRA_PROTECTED_UDIDS <<<"${PROTECTED_EXTRA//,/ }"
  PROTECTED_UDIDS+=("${EXTRA_PROTECTED_UDIDS[@]}")
fi

# The simulator device sets. The protected simulators are kept in their own
# set, a sibling of the default one, so a tool that lists only the default set
# never sees them. This also covers a call to the absolute /usr/bin/xcrun,
# which the PATH guard cannot intercept: it, too, reads the default set unless
# pointed elsewhere with --set. Both paths can be overridden, mainly for tests.
PROTECTED_SET=${SIM_LEASE_PROTECTED_SET:-$HOME/Library/Developer/CoreSimulator/ProtectedDevices}
# shellcheck disable=SC2034 # used by sim-lease, not by the guard
DEFAULT_SET=${SIM_LEASE_DEFAULT_SET:-$HOME/Library/Developer/CoreSimulator/Devices}

# normalize_path P: P with a leading ~ expanded, trailing slashes removed, and,
# when it exists, symlinks resolved. Used to recognize the protected set
# however its --set path is written (a trailing slash, a .. segment, a symlink).
normalize_path() {
  local p=${1:-}
  # shellcheck disable=SC2088 # a literal ~, as a caller may pass it quoted
  case $p in
    '~') p=$HOME ;;
    '~/'*) p=$HOME/${p#'~/'} ;;
  esac
  if [[ -d $p ]] && (cd -P -- "$p" 2>/dev/null && pwd -P); then
    return 0
  fi
  while [[ $p == */ && $p != / ]]; do p=${p%/}; done
  printf '%s\n' "$p"
}

# is_protected_set PATH: PATH points at the protected device set: the same
# directory (inode), which also catches a case variant on a case-insensitive
# filesystem, or the same normalized path, for a set that does not exist yet.
is_protected_set() {
  local p=${1:-}
  [[ -n $p ]] || return 1
  # shellcheck disable=SC2088 # a literal ~, as a caller may pass it quoted
  case $p in
    '~') p=$HOME ;;
    '~/'*) p=$HOME/${p#'~/'} ;;
  esac
  if [[ -e $p && -e $PROTECTED_SET && $p -ef $PROTECTED_SET ]]; then
    return 0
  fi
  [[ $(normalize_path "$p") == "$(normalize_path "$PROTECTED_SET")" ]]
}

is_protected_udid() {
  local candidate=${1^^} protected
  for protected in "${PROTECTED_UDIDS[@]}"; do
    [[ $candidate == "${protected^^}" ]] && return 0
  done
  return 1
}

is_protected_name() {
  local candidate=$1 protected
  for protected in "${PROTECTED_NAMES[@]}"; do
    [[ $candidate == "$protected" ]] && return 0
  done
  return 1
}
