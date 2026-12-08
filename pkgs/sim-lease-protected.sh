# shellcheck shell=bash
# Known non-pool devices, shared by sim-lease and its xcrun/simctl/xcodebuild
# guard (the packaging puts this file in front of both). sim-lease never acts
# on them, and the guard refuses every call that names one, whatever the lease
# state. This list is additive: an environment variable can protect more UDIDs,
# but cannot remove a built-in protection.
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
