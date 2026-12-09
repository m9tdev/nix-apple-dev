#!/usr/bin/env bash
# Guard tests for sim-lease: the xcrun/simctl/xcodebuild shims shipped next to
# sim-lease must refuse simctl calls, and xcodebuild destinations, on a leased
# pool sim from anyone but its lease, and refuse the ambiguous `booted` and
# `all` targets while a lease is live. Protected sims are refused always. The
# lease holder itself, sim-lease's own calls, and other simulators are not
# affected. Runs against a stateful fake xcrun, simslim and plutil, and a fake
# xcodebuild; the protected UDIDs only ever reach these fakes.
#
# The main case: a helper outside the lease (for example one whose own lease
# is still queued, or one that read a stale UDID left by an earlier lease)
# runs simctl on a UDID that another lease holds. It must fail loudly.
#
# The shims are expected next to sim-lease (bin/xcrun, bin/simctl).
# The sim-lease under test must call simslim through $FAKE_SIMSLIM; see
# tests/sim-lease-local.sh, or the flake's sim-lease-guard check.
# Commands for the leased sim expand $SIM_UDID themselves.
# shellcheck disable=SC2016
set -euo pipefail

SIM_LEASE=${1:?usage: sim-lease-guard.sh /path/to/sim-lease}
GUARD=$(cd "$(dirname "$SIM_LEASE")" && pwd)
GBO=EDD04C40-B5A6-4135-A2BB-19444D4E00B4
DUO_BASE=E1C0D127-94F5-4FF6-B9D8-400507B67947
IPHONE_1=11111111-1111-4111-8111-111111111111
IPHONE_2=22222222-2222-4222-8222-222222222222
OTHER=33333333-3333-4333-8333-333333333333
# Resolved: the guard logs the paths a process runs with symlinks resolved, and
# on macOS the temporary directory is under /var, a symlink to /private/var.
TMP=$(cd "$(mktemp -d)" && pwd -P)
LEASE_PID=
HOLDER=
DAEMON=
# stop PID...: kill each process and wait until it is gone, whether it is
# this shell's child (reaped here) or not (started by a lease's command).
stop() {
  local pid
  [[ $# -gt 0 ]] || return 0
  kill "$@" 2>/dev/null || true
  for pid in "$@"; do
    wait "$pid" 2>/dev/null || true
  done
  for _ in $(seq 100); do
    kill -0 "$@" 2>/dev/null || return 0
    sleep 0.1
  done
  kill -9 "$@" 2>/dev/null || true
}
# Every background helper is stopped on the way out, whether the test passed,
# failed or was interrupted.
cleanup() {
  local pids=()
  touch "$TMP/go" "$TMP/go-8" "$TMP/q9/go" "$TMP/q10/go" "$TMP/fake/resume" 2>/dev/null || true
  [[ ! -f $TMP/bg.pids ]] || mapfile -t pids <"$TMP/bg.pids"
  [[ ! -f $TMP/q9/daemon.pid ]] || pids+=("$(cat "$TMP/q9/daemon.pid")")
  [[ -z $HOLDER ]] || pids+=("$HOLDER")
  [[ -z $DAEMON ]] || pids+=("$DAEMON")
  [[ -z $LEASE_PID ]] || pids+=("$LEASE_PID")
  stop "${pids[@]}"
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$TMP/bin" "$TMP/state" "$TMP/fake/apps" "$TMP/fake/slim"
export SIM_LEASE_PREFIX=pool-test-
export SIM_LEASE_STATE_DIR=$TMP/state
# No protected device set: these fakes model the default set only.
export SIM_LEASE_PROTECTED_SET=$TMP/no-protected-set
export SIM_LEASE_POLL_INTERVAL=0.2
unset SIM_LEASE_POOL_SIZE SIM_LEASE_DUO_POOL_SIZE SIM_LEASE_DEVICE_TYPE SIM_LEASE_RUNTIME
unset SIM_LEASE_MAX_BOOTED SIM_LEASE_PROTECTED_UDIDS SIM_LEASE_TOKEN SIM_UDID
export XCRUN_TRACE=$TMP/trace
export FAKE=$TMP/fake
export FAKE_DEVICES=$FAKE/devices.json
export FAKE_PROTECTED="$GBO $DUO_BASE"
export FAKE_SIMSLIM=$TMP/bin/simslim

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[[ -x $GUARD/xcrun && -x $GUARD/simctl && -x $GUARD/xcodebuild ]] ||
  fail "no xcrun/simctl/xcodebuild guard shims next to $SIM_LEASE"

cat >"$TMP/bin/fake-lib" <<'SH'
exec 7>>"$FAKE/devices.lock"
flock 7
touch_udid() {
  local p
  for p in $FAKE_PROTECTED; do
    if [[ ${1^^} == "$p" ]]; then
      echo "$0 $*" >>"$FAKE/violations"
      echo "fake: refusing to touch protected $1" >&2
      exit 98
    fi
  done
}
get_state() {
  jq -r --arg u "$1" '[.devices[][] | select(.udid == $u or .name == $u) | .state][0] // "missing"' "$FAKE_DEVICES"
}
set_state() {
  jq --arg u "$1" --arg s "$2" \
    '.devices |= map_values(map(if .udid == $u or .name == $u then .state = $s else . end))' \
    "$FAKE_DEVICES" >"$FAKE_DEVICES.tmp"
  mv "$FAKE_DEVICES.tmp" "$FAKE_DEVICES"
}
SH

# The real xcrun stand-in. Any device operation that reaches it is recorded in
# the trace; `booted` and `all` succeed, so a guard that misses them fails the test.
cat >"$TMP/bin/xcrun" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$XCRUN_TRACE"
# A test can hold sim-lease in its release cleanup: with $FAKE/pause set, the
# keychain reset waits (outside the device lock) until $FAKE/resume exists.
if [[ -e $FAKE/pause && $1 == simctl && ${2:-} == keychain ]]; then
  touch "$FAKE/paused"
  while [[ ! -e $FAKE/resume ]]; do sleep 0.1; done
fi
# shellcheck source=/dev/null
source "$(dirname "$0")/fake-lib"
case "$*" in
  '--show-sdk-path')
    echo /fake/sdk
    exit 0
    ;;
  'simctl list devicetypes --json')
    echo '{"devicetypes":[{"name":"iPhone 17","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17"}]}'
    exit 0
    ;;
  'simctl list runtimes --json')
    echo '{"runtimes":[{"isAvailable":true,"platform":"iOS","version":"27.2","name":"iOS 27.2","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","supportedDeviceTypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17"}]}]}'
    exit 0
    ;;
  'simctl list devices --json')
    cat "$FAKE_DEVICES"
    exit 0
    ;;
  'simctl list devices booted --json')
    jq '.devices |= map_values(map(select(.state == "Booted")))' "$FAKE_DEVICES"
    exit 0
    ;;
esac
[[ $1 == simctl && $# -ge 3 ]] || { echo "unexpected xcrun $*" >&2; exit 99; }
udid=$3
[[ $udid == booted || $udid == all ]] && exit 0
touch_udid "$udid"
case $2 in
  boot) set_state "$udid" Booted ;;
  shutdown) set_state "$udid" Shutdown ;;
  bootstatus) [[ $(get_state "$udid") == Booted ]] || set_state "$udid" Booted ;;
  listapps)
    jq -Rn '[inputs | {key: ., value: {}}] | from_entries + {"com.apple.mobilesafari": {}}' \
      "$FAKE/apps/$udid" 2>/dev/null || echo '{"com.apple.mobilesafari": {}}'
    ;;
  install) basename "$4" .app >>"$FAKE/apps/$udid" ;;
  uninstall)
    grep -vxF -- "$4" "$FAKE/apps/$udid" >"$FAKE/apps/$udid.tmp" || true
    mv "$FAKE/apps/$udid.tmp" "$FAKE/apps/$udid"
    ;;
  keychain | io | launch | openurl | terminate | spawn | ui) ;;
  *)
    echo "unexpected xcrun $*" >&2
    exit 99
    ;;
esac
SH

cat >"$TMP/bin/plutil" <<'SH'
#!/usr/bin/env bash
cat "${!#}"
SH

# The real xcodebuild stand-in: it records every call in the trace and exits 0,
# so a build or test the guard should have refused shows up as a trace entry.
cat >"$TMP/bin/xcodebuild" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'xcodebuild %s\n' "$*" >>"$XCRUN_TRACE"
exit 0
SH

cat >"$TMP/bin/simslim" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'simslim %s\n' "$*" >>"$XCRUN_TRACE"
case $1 in
  verify) exit 0 ;;
  *) echo "unexpected simslim $*" >&2; exit 99 ;;
esac
SH
chmod +x "$TMP/bin/xcrun" "$TMP/bin/plutil" "$TMP/bin/simslim" "$TMP/bin/xcodebuild"
# The fake is the "real" xcrun; the guard goes in front only where a test says so.
export PATH=$TMP/bin:$PATH
GUARDED_PATH=$GUARD:$PATH

jq -n --arg i1 "$IPHONE_1" --arg i2 "$IPHONE_2" --arg gbo "$GBO" --arg base "$DUO_BASE" \
  --arg other "$OTHER" '
  {devices: {
    "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
      {name: "pool-test-iphone-1", udid: $i1, state: "Shutdown", isAvailable: true,
        deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17"},
      {name: "pool-test-iphone-2", udid: $i2, state: "Shutdown", isAvailable: true,
        deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17"},
      {name: "GBO Wallet VM-test", udid: $gbo, state: "Shutdown", isAvailable: true,
        deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17"},
      {name: "iPhone Duo", udid: $base, state: "Shutdown", isAvailable: true,
        deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"},
      {name: "My own iPhone", udid: $other, state: "Shutdown", isAvailable: true,
        deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17"}]
  }}' >"$FAKE_DEVICES"
: >"$FAKE/apps/$IPHONE_1"
: >"$FAKE/apps/$IPHONE_2"
: >"$XCRUN_TRACE"

state_of() {
  jq -r --arg u "$1" '[.devices[][] | select(.udid == $u) | .state][0]' "$FAKE_DEVICES"
}

# outside CMD...: run CMD as a session outside any lease, with the guard first
# on PATH (as an installed sim-lease puts it). Sets OUT and RC.
outside() {
  set +e
  OUT=$(env -u SIM_LEASE_TOKEN PATH="$GUARDED_PATH" "$@" 2>&1)
  RC=$?
  set -e
}

# expect_refused WHAT: the last outside call failed loudly and reached nothing.
expect_refused() {
  [[ $RC -ne 0 ]] || fail "$1 was not refused: $OUT"
  grep -q 'sim-lease-guard: refusing' <<<"$OUT" || fail "$1: no clear refusal message: $OUT"
}

no_foreign_mutation() {
  # Nothing else touches the sim while it is leased: any non-list call on it is foreign.
  if grep -vE '^simctl list ' "$XCRUN_TRACE" |
    grep -Eiq "$IPHONE_1|pool-test-iphone-1| (booted|all)( |\$)"; then
    fail "an outside call reached the leased sim: $(cat "$XCRUN_TRACE")"
  fi
}

# 1. A lease holds pool-test-iphone-1. sim-lease itself runs with the guard
#    first on PATH, as on a host where the package is installed in the profile.
#    The holder's own simctl calls on $SIM_UDID work.
PATH=$GUARDED_PATH "$SIM_LEASE" run -- sh -c '
  rc=0
  [ "$(sed -n 2p "$(command -v xcrun)")" = "# sim-lease-guard: shim for xcrun and simctl" ] || rc=10
  xcrun simctl install "$SIM_UDID" /tmp/Holder.app || rc=11
  xcrun simctl launch "$SIM_UDID" com.example.holder || rc=12
  simctl io "$SIM_UDID" screenshot /dev/null || rc=13
  xcodebuild -destination "platform=iOS Simulator,id=$SIM_UDID" test || rc=14
  echo "$rc" >"'"$TMP"'/holder-rc"
  echo "$SIM_UDID" >"'"$TMP"'/ready"
  while [ ! -e "'"$TMP"'/go" ]; do sleep 0.1; done' >"$TMP/lease.out" 2>&1 &
LEASE_PID=$!
for _ in $(seq 100); do
  [[ -e $TMP/ready ]] && break
  kill -0 "$LEASE_PID" 2>/dev/null || fail "the lease ended early: $(cat "$TMP/lease.out")"
  sleep 0.1
done
[[ -e $TMP/ready ]] || fail "the lease did not start: $(cat "$TMP/lease.out")"
[[ $(cat "$TMP/ready") == "$IPHONE_1" ]] || fail "unexpected leased sim $(cat "$TMP/ready")"
[[ $(cat "$TMP/holder-rc") == 0 ]] || fail "the lease holder's own simctl calls failed (code $(cat "$TMP/holder-rc")): $(cat "$TMP/lease.out")"
grep -q '^Holder$' "$FAKE/apps/$IPHONE_1" || fail "the holder's install did not reach the sim"
grep -q "^xcodebuild .*id=$IPHONE_1" "$XCRUN_TRACE" ||
  fail "the holder's own xcodebuild on its sim did not reach the real tool: $(cat "$XCRUN_TRACE")"
: >"$XCRUN_TRACE"

# 2. The main case: a helper whose own lease is still queued, or which read a
#    stale UDID from a file left by an earlier lease, targets the leased sim.
echo "$IPHONE_1" >"$TMP/stale-udid"
outside sh -c 'xcrun simctl install "$(cat "$1")" /tmp/Other.app' sh "$TMP/stale-udid"
expect_refused 'xcrun simctl install on a stale UDID'
grep -q "$IPHONE_1" <<<"$OUT" || fail "the refusal does not name the UDID: $OUT"
grep -q 'pool-test-iphone-1' <<<"$OUT" || fail "the refusal does not name the pool sim: $OUT"
outside env SIM_UDID="$IPHONE_1" sh -c 'xcrun simctl io "$SIM_UDID" sendkey 0'
expect_refused 'a stale SIM_UDID'
outside xcrun simctl launch "${IPHONE_1,,}" com.example.other
expect_refused 'a lower-case UDID'
outside simctl openurl "$IPHONE_1" 'myapp://perf-monitor'
expect_refused 'the simctl shim'
outside xcrun --sdk iphonesimulator simctl terminate "$IPHONE_1" com.example.holder
expect_refused 'xcrun --sdk ... simctl'
outside xcrun -r simctl shutdown "$IPHONE_1"
expect_refused 'xcrun -r simctl'
outside xcrun simctl install pool-test-iphone-1 /tmp/Other.app
expect_refused 'the pool sim by name'
# A script that saved the UDID and drives the sim later: deep links and
# appearance changes are refused like any other call.
outside sh -c 'xcrun simctl openurl "$(cat "$1")" myapp://perf-monitor' sh "$TMP/stale-udid"
expect_refused 'xcrun simctl openurl on a stale UDID'
[[ $RC -eq 77 ]] || fail "openurl from outside the lease exited $RC, not 77"
outside sh -c 'xcrun simctl ui "$(cat "$1")" appearance dark' sh "$TMP/stale-udid"
expect_refused 'xcrun simctl ui appearance on a stale UDID'
[[ $RC -eq 77 ]] || fail "ui appearance from outside the lease exited $RC, not 77"
outside simctl ui "$IPHONE_1" appearance dark
expect_refused 'simctl ui appearance through the simctl shim'
[[ $RC -eq 77 ]] || fail "ui appearance through the simctl shim exited $RC, not 77"
# A token from an earlier lease does not open a later one.
outside env SIM_LEASE_TOKEN=0123456789abcdef0123456789abcdef xcrun simctl install "$IPHONE_1" /tmp/Other.app
expect_refused 'a stale lease token'
no_foreign_mutation
[[ $(state_of "$IPHONE_1") == Booted ]] || fail "an outside call changed the leased sim"
grep -q '^Other$' "$FAKE/apps/$IPHONE_1" && fail "an outside install reached the leased sim"

# 3. `booted` and `all` are refused while a lease is live: they can resolve to
#    a leased sim. Listing (where `booted` is a filter) is not a target.
outside xcrun simctl io booted screenshot /dev/null
expect_refused 'booted'
outside simctl install booted /tmp/Other.app
expect_refused 'booted through the simctl shim'
outside xcrun simctl shutdown all
expect_refused 'shutdown all'
no_foreign_mutation
outside xcrun simctl list devices booted --json
[[ $RC -eq 0 ]] || fail "listing booted devices was refused: $OUT"

# 4. Other simulators and other xcrun tools pass straight through.
outside xcrun simctl boot "$OTHER"
[[ $RC -eq 0 && $(state_of "$OTHER") == Booted ]] || fail "a non-pool sim was blocked: $OUT"
outside xcrun simctl shutdown "$OTHER"
[[ $RC -eq 0 && $(state_of "$OTHER") == Shutdown ]] || fail "a non-pool sim was blocked: $OUT"
outside xcrun --show-sdk-path
[[ $RC -eq 0 && $OUT == /fake/sdk ]] || fail "xcrun --show-sdk-path did not pass through: $OUT"
# The free pool sim is not leased; the guard does not stand in the way.
outside xcrun simctl listapps "$IPHONE_2"
[[ $RC -eq 0 ]] || fail "an unleased sim was refused: $OUT"
[[ ! -s $FAKE/violations ]] || fail "a protected UDID was touched: $(cat "$FAKE/violations")"

# fake_lease UDID JSON-FIELDS: a live lease record for UDID, held by a sleeper,
# with the given fields (a record made by an older sim-lease has no token).
fake_lease() {
  sleep 60 &
  HOLDER=$!
  jq -n --arg udid "$1" --argjson pid "$HOLDER" "{udid: \$udid, pid: \$pid} + $2" \
    >"$TMP/state/pool-test-/leases/$1"
}
drop_fake_lease() {
  rm -f "$TMP/state/pool-test-/leases/$1"
  kill "$HOLDER" 2>/dev/null || true
  wait "$HOLDER" 2>/dev/null || true
  HOLDER=
}

# 4a. A record with empty fields keeps the others in place (no "since unknown").
fake_lease "$IPHONE_2" '{name: "", state: "running", token: "feedfacefeedfacefeedfacefeedface", started: "2026-01-01T00:00:00Z"}'
outside xcrun simctl listapps "$IPHONE_2"
expect_refused 'a lease record with an empty name'
grep -q "PID $HOLDER since 2026-01-01T00:00:00Z," <<<"$OUT" || fail "fields of a lease record were misread: $OUT"
# 4b. Every device of `pair`, and --udid= values, are checked.
outside xcrun simctl pair "$OTHER" "$IPHONE_2"
expect_refused 'the second device of pair'
outside xcrun simctl io --udid="$IPHONE_2" screenshot /dev/null
expect_refused 'a --udid= value'
drop_fake_lease "$IPHONE_2"

# 4c. A lease made by a sim-lease without the guard has no token. Its holder
#     (and its cleanup) cannot show one, so the guard lets calls on it through.
fake_lease "$IPHONE_2" '{name: "pool-test-iphone-2", state: "running", started: "2026-01-01T00:00:00Z"}'
outside xcrun simctl listapps "$IPHONE_2"
[[ $RC -eq 0 ]] || fail "a lease without a token blocked its own holder: $OUT"
outside simctl keychain pool-test-iphone-2 reset
[[ $RC -eq 0 ]] || fail "a lease without a token blocked its own holder: $OUT"
drop_fake_lease "$IPHONE_2"

# 4d. xcodebuild goes through the guard too. A build or test whose
#     -destination names a leased sim, by UDID or by its pool name, is refused
#     from outside the lease; the lease holder's own build on $SIM_UDID (in 1)
#     is not. Builds on other sims and generic destinations pass.
: >"$XCRUN_TRACE"
outside xcodebuild -destination 'platform=iOS Simulator,id='"$IPHONE_1" test -scheme App
expect_refused 'xcodebuild -destination id= on a leased sim'
[[ $RC -eq 77 ]] || fail "xcodebuild on a leased sim exited $RC, not 77"
grep -q "$IPHONE_1" <<<"$OUT" || fail "the xcodebuild refusal does not name the UDID: $OUT"
outside xcodebuild test -scheme App -destination 'platform=iOS Simulator,id='"${IPHONE_1,,}"
expect_refused 'xcodebuild -destination with a lower-case leased UDID'
outside xcodebuild -destination 'platform=iOS Simulator,name=pool-test-iphone-1' test
expect_refused 'xcodebuild -destination name= on a leased sim'
outside xcodebuild -destination='platform=iOS Simulator,id='"$IPHONE_1" test
expect_refused 'xcodebuild -destination=SPEC on a leased sim'
outside xcrun xcodebuild -destination 'platform=iOS Simulator,id='"$IPHONE_1" test
expect_refused 'xcrun xcodebuild -destination on a leased sim'
outside xcrun -sdk iphonesimulator xcodebuild -destination 'platform=iOS Simulator,id='"$IPHONE_1" test
expect_refused 'xcrun -sdk iphonesimulator xcodebuild -destination on a leased sim'
# Every specifier counts, not only the first or the last.
outside xcodebuild -destination 'generic/platform=iOS' -destination 'platform=iOS Simulator,id='"$IPHONE_1" test
expect_refused 'a leased id= after a generic destination'
outside xcodebuild -destination 'platform=iOS Simulator,id='"$IPHONE_1" -destination 'generic/platform=iOS' test
expect_refused 'a leased id= before a generic destination'
# The double-dash spelling, and quoted values, name the same sim.
outside xcodebuild --destination 'platform=iOS Simulator,id='"$IPHONE_1" test
expect_refused 'xcodebuild --destination SPEC on a leased sim'
outside xcodebuild --destination='platform=iOS Simulator,id='"$IPHONE_1" test
expect_refused 'xcodebuild --destination=SPEC on a leased sim'
outside xcodebuild -destination 'platform=iOS Simulator,id="'"$IPHONE_1"'"' test
expect_refused 'xcodebuild with a double-quoted leased id'
outside xcodebuild -destination "platform=iOS Simulator,id='$IPHONE_1'" test
expect_refused 'xcodebuild with a single-quoted leased id'
outside xcodebuild -destination 'platform=iOS Simulator,name="pool-test-iphone-1"' test
expect_refused 'xcodebuild with a double-quoted leased name'
# Another live lease's token does not open this lease's sim.
fake_lease "$IPHONE_2" '{name: "pool-test-iphone-2", state: "running", token: "feedfacefeedfacefeedfacefeedface"}'
outside env SIM_LEASE_TOKEN=feedfacefeedfacefeedfacefeedface \
  xcodebuild -destination 'platform=iOS Simulator,id='"$IPHONE_1" test
expect_refused "xcodebuild on a leased sim with another lease's token"
drop_fake_lease "$IPHONE_2"
grep -q "$IPHONE_1" "$XCRUN_TRACE" && fail "a refused xcodebuild reached the real tool: $(cat "$XCRUN_TRACE")"
outside xcodebuild -destination 'platform=iOS Simulator,id='"$OTHER" build
[[ $RC -eq 0 ]] || fail "xcodebuild on a non-pool sim was blocked: $OUT"
outside xcodebuild -destination 'platform=iOS Simulator,id='"$IPHONE_2" build
[[ $RC -eq 0 ]] || fail "xcodebuild on a free pool sim was blocked: $OUT"
outside xcodebuild -destination 'generic/platform=iOS' build
[[ $RC -eq 0 ]] || fail "xcodebuild with a generic destination was blocked: $OUT"
outside xcodebuild -version
[[ $RC -eq 0 ]] || fail "xcodebuild -version was blocked: $OUT"

# 4e. The protected-UDID blocklist: the base iPhone Duo ($DUO_BASE) and GBO
#     Wallet VM-test ($GBO) are refused by every shim, by UDID (any case) or by
#     name, whatever the lease state. Nothing reaches the real tool.
: >"$XCRUN_TRACE"
for blocked in "$DUO_BASE" "$GBO" "${GBO,,}"; do
  outside xcrun simctl boot "$blocked"
  expect_refused "xcrun simctl boot on blocklisted $blocked"
  [[ $RC -eq 77 ]] || fail "a blocklisted UDID exited $RC, not 77"
  outside simctl shutdown "$blocked"
  expect_refused "simctl shutdown on blocklisted $blocked"
  outside xcrun simctl spawn "$blocked" launchctl list
  expect_refused "simctl spawn on blocklisted $blocked"
  outside xcodebuild -destination 'platform=iOS Simulator,id='"$blocked" test
  expect_refused "xcodebuild on blocklisted $blocked"
done
outside xcrun simctl boot 'iPhone Duo'
expect_refused 'simctl boot on the base iPhone Duo by name'
outside xcrun simctl erase 'GBO Wallet VM-test'
expect_refused 'simctl erase on GBO Wallet VM-test by name'
outside xcodebuild -destination 'platform=iOS Simulator,name=iPhone Duo' test
expect_refused 'xcodebuild on the base iPhone Duo by name'
outside xcodebuild -destination 'platform=iOS Simulator,name="iPhone Duo"' test
expect_refused 'xcodebuild on the base iPhone Duo by double-quoted name'
outside xcodebuild --destination "platform=iOS Simulator,id='$GBO'" test
expect_refused 'xcodebuild --destination on GBO Wallet by single-quoted UDID'
# The lease token does not open a blocklisted sim either.
outside env SIM_LEASE_TOKEN="$(jq -r .token "$TMP/state/pool-test-/leases/$IPHONE_1")" \
  xcrun simctl boot "$DUO_BASE"
expect_refused 'a blocklisted UDID with a live lease token'
if grep -vE '^simctl list ' "$XCRUN_TRACE" | grep -q .; then
  fail "a blocklisted call reached the real tool: $(cat "$XCRUN_TRACE")"
fi
[[ ! -s $FAKE/violations ]] || fail "a protected UDID was touched: $(cat "$FAKE/violations")"

# 5. The lease releases cleanly through the guard (its own cleanup is not
#    refused), and reports how many outside calls on its sim were refused.
touch "$TMP/go"
wait "$LEASE_PID" || fail "the lease failed: $(cat "$TMP/lease.out")"
LEASE_PID=
[[ $(state_of "$IPHONE_1") == Shutdown ]] || fail "the lease left its sim $(state_of "$IPHONE_1")"
grep -q "^simctl uninstall $IPHONE_1 Holder" "$XCRUN_TRACE" || fail "release did not wipe the holder's app"
grep -q 'refused 25 calls on this sim from outside the lease' "$TMP/lease.out" ||
  fail "release did not report the refused calls: $(cat "$TMP/lease.out")"
[[ -z $(ls -A "$TMP/state/pool-test-/leases") ]] || fail "lease records left"

# 6. With no live lease, `booted` passes through again (non-pool use); a live
#    lease without a token still makes it ambiguous.
outside xcrun simctl io booted screenshot /dev/null
[[ $RC -eq 0 ]] || fail "booted was refused with no live lease: $OUT"
# The blocklist holds with no live lease too.
outside xcrun simctl boot "$DUO_BASE"
expect_refused 'a blocklisted UDID with no live lease'
outside xcodebuild -destination 'platform=iOS Simulator,id='"$GBO" test
expect_refused 'xcodebuild on a blocklisted UDID with no live lease'
fake_lease "$IPHONE_2" '{name: "pool-test-iphone-2", state: "running"}'
outside xcrun simctl io booted screenshot /dev/null
expect_refused 'booted while a lease without a token is live'
drop_fake_lease "$IPHONE_2"
[[ ! -s $FAKE/violations ]] || fail "a protected UDID was touched: $(cat "$FAKE/violations")"

# 7. Argent's daemon (npm @swmansion/argent: node running
#    node_modules/@swmansion/argent/dist/tool-server.cjs) outlives the lease
#    that started it, so it never holds the current lease's token. It may call
#    simctl on the UDID of the one running lease, and nothing else.
#    The stand-in: a copy of bash named `node`, running a script at argent's
#    path that makes the simctl call it is given (argent runs `xcrun simctl`
#    itself, so the guard's parent is the daemon).
ARGENT_DIR=$TMP/project/node_modules/@swmansion/argent
ARGENT_SCRIPT=$ARGENT_DIR/dist/tool-server.cjs
mkdir -p "$ARGENT_DIR/dist" "$TMP/node-bin" "$TMP/fake-node"
cp "$(command -v bash)" "$TMP/node-bin/node"
cat >"$ARGENT_SCRIPT" <<'SH'
"$@"
rc=$?
exit "$rc"
SH
cp "$ARGENT_SCRIPT" "$TMP/project/other-tool.cjs"
# Argent's path, but the file there is a symlink to another script.
LINKED_SCRIPT=$TMP/linked/node_modules/@swmansion/argent/dist/tool-server.cjs
mkdir -p "${LINKED_SCRIPT%/*}"
ln -s "$TMP/project/other-tool.cjs" "$LINKED_SCRIPT"
ln -s "$(command -v bash)" "$TMP/fake-node/node"

# argent SUBCOMMAND UDID [ARG...]: the daemon runs `xcrun simctl` on UDID, with
# the token of an earlier lease still in its environment. Sets OUT and RC.
argent() {
  local subcommand=$1 udid=$2
  shift 2
  outside env SIM_LEASE_TOKEN=0123456789abcdef0123456789abcdef \
    "$TMP/node-bin/node" "$ARGENT_SCRIPT" xcrun simctl "$subcommand" "$udid" "$@"
}

: >"$XCRUN_TRACE"
# 7a. One running lease: argent's daemon reaches its sim.
fake_lease "$IPHONE_2" '{name: "pool-test-iphone-2", state: "running", token: "feedfacefeedfacefeedfacefeedface"}'
argent spawn "$IPHONE_2" launchctl list
[[ $RC -eq 0 ]] || fail "argent's daemon was refused on the leased sim: $OUT"
grep -q "^simctl spawn $IPHONE_2 launchctl list\$" "$XCRUN_TRACE" || fail "argent's spawn did not reach the leased sim"
argent launch "${IPHONE_2,,}" com.example.holder
[[ $RC -eq 0 ]] || fail "argent's daemon was refused on the leased sim (lower-case UDID): $OUT"
# Each call let through is logged for audits, apart from refusals.
[[ $(grep -F $'\tfeedfacefeedfacefeedfacefeedface\t' "$TMP/state/guard.log" | grep -cF $'\tallowed: ') == 2 ]] ||
  fail "argent's calls were not logged once each: $(cat "$TMP/state/guard.log")"
grep -E $'\tfeedfacefeedfacefeedfacefeedface\tpid=[0-9]+ ppid=[0-9]+\tsimctl spawn '"$IPHONE_2"$'\tallowed: argent daemon '"$TMP/node-bin/node $ARGENT_SCRIPT"'$' \
  "$TMP/state/guard.log" >/dev/null || fail "argent's allowed spawn is not in the guard log: $(cat "$TMP/state/guard.log")"
# ... but not to erase or delete it, nor by name.
argent erase "$IPHONE_2"
expect_refused 'argent erasing the leased sim'
argent delete "$IPHONE_2"
expect_refused 'argent deleting the leased sim'
argent spawn pool-test-iphone-2 launchctl list
expect_refused 'argent naming the leased sim instead of its UDID'

# 7b. Anyone else outside the lease is still refused: the same script under
#     another interpreter, a symlink called node, or node running another script.
outside bash "$ARGENT_SCRIPT" xcrun simctl spawn "$IPHONE_2" launchctl list
expect_refused "argent's script run by bash"
outside "$TMP/fake-node/node" "$ARGENT_SCRIPT" xcrun simctl spawn "$IPHONE_2" launchctl list
expect_refused 'a symlink named node'
outside "$TMP/node-bin/node" "$TMP/project/other-tool.cjs" xcrun simctl spawn "$IPHONE_2" launchctl list
expect_refused 'node running another script'
outside "$TMP/node-bin/node" "$LINKED_SCRIPT" xcrun simctl spawn "$IPHONE_2" launchctl list
expect_refused "node running a symlink at argent's path"
outside xcrun simctl spawn "$IPHONE_2" launchctl list
expect_refused 'a plain outside call'
drop_fake_lease "$IPHONE_2"

# 7c. No running lease: a lease still booting (sim-lease is cleaning the sim)
#     is not open to argent.
fake_lease "$IPHONE_2" '{name: "pool-test-iphone-2", state: "booting", token: "feedfacefeedfacefeedfacefeedface"}'
argent spawn "$IPHONE_2" launchctl list
expect_refused 'argent on a lease that is still booting'
drop_fake_lease "$IPHONE_2"

# 7d. Two live leases: the daemon serves no lease in particular, so it cannot
#     be told which sim is its own; another agent's sim stays closed.
fake_lease "$IPHONE_1" '{name: "pool-test-iphone-1", state: "running", token: "0badc0de0badc0de0badc0de0badc0de"}'
HOLDER_1=$HOLDER
fake_lease "$IPHONE_2" '{name: "pool-test-iphone-2", state: "running", token: "feedfacefeedfacefeedfacefeedface"}'
argent spawn "$IPHONE_1" launchctl list
expect_refused 'argent on a sim while another lease is live'
argent spawn "$IPHONE_2" launchctl list
expect_refused 'argent on a sim while another lease is live'
drop_fake_lease "$IPHONE_2"
HOLDER=$HOLDER_1
drop_fake_lease "$IPHONE_1"

# 7e. A protected sim is never opened to argent, even if a lease record names it.
mkdir -p "$TMP/state/pool-test-/leases"
for udid in "$GBO" "$DUO_BASE"; do
  fake_lease "$udid" '{name: "pool-test-iphone-1", state: "running", token: "feedfacefeedfacefeedfacefeedface"}'
  argent spawn "$udid" launchctl list
  expect_refused "argent on protected $udid"
  drop_fake_lease "$udid"
done
if grep -vE '^simctl list ' "$XCRUN_TRACE" | grep -vE "^simctl (spawn $IPHONE_2 launchctl list|launch ${IPHONE_2,,} com.example.holder)\$" | grep -q .; then
  fail "a refused argent call reached xcrun: $(cat "$XCRUN_TRACE")"
fi
[[ ! -s $FAKE/violations ]] || fail "a protected UDID was touched: $(cat "$FAKE/violations")"

# 8. A real lease: argent's daemon reaches its sim while the command runs, but
#    not once the lease is releasing (sim-lease is cleaning the sim). The
#    release report counts only refusals, not calls let through.
PATH=$GUARDED_PATH "$SIM_LEASE" run -- sh -c '
  echo "$SIM_UDID" >"'"$TMP"'/ready-8"
  while [ ! -e "'"$TMP"'/go-8" ]; do sleep 0.1; done' >"$TMP/lease-8.out" 2>&1 &
LEASE_PID=$!
for _ in $(seq 100); do
  [[ -e $TMP/ready-8 ]] && break
  kill -0 "$LEASE_PID" 2>/dev/null || fail "the second lease ended early: $(cat "$TMP/lease-8.out")"
  sleep 0.1
done
LEASED=$(cat "$TMP/ready-8") || fail "the second lease did not start: $(cat "$TMP/lease-8.out")"
argent spawn "$LEASED" launchctl list
[[ $RC -eq 0 ]] || fail "argent's daemon was refused on a running lease: $OUT"
touch "$FAKE/pause" "$TMP/go-8"
for _ in $(seq 100); do
  [[ -e $FAKE/paused ]] && break
  sleep 0.1
done
[[ -e $FAKE/paused ]] || fail "the release did not reach its keychain reset: $(cat "$TMP/lease-8.out")"
[[ $(jq -r .state "$TMP/state/pool-test-/leases/$LEASED") == releasing ]] ||
  fail "the lease record is not marked releasing during cleanup: $(cat "$TMP/state/pool-test-/leases/$LEASED")"
argent spawn "$LEASED" launchctl list
expect_refused 'argent during the release cleanup'
touch "$FAKE/resume"
wait "$LEASE_PID" || fail "the second lease failed: $(cat "$TMP/lease-8.out")"
LEASE_PID=
rm -f "$FAKE/pause" "$FAKE/paused" "$FAKE/resume"
grep -q 'refused 1 calls on this sim from outside the lease' "$TMP/lease-8.out" ||
  fail "the release report miscounted refusals: $(cat "$TMP/lease-8.out")"
[[ ! -s $FAKE/violations ]] || fail "a protected UDID was touched: $(cat "$FAKE/violations")"

# 9-10. Replays of real sessions: argent's daemon, outside the lease or a
#    child of the lease's command, while two leases run. An agent drives its
#    leased sim from inside its lease with argent's command-line client
#    (`argent run describe --udid $SIM_UDID`, run by the lease's command). The
#    client sends each tool call to the daemon over HTTP on 127.0.0.1 and
#    waits; the daemon runs the simctl calls, for describe `simctl spawn UDID
#    defaults write com.apple.Accessibility AutomationEnabled -bool true` and
#    its ax-service binary. Every daemon also prepares each booted sim for its
#    native devtools on its own (`simctl spawn UDID launchctl setenv
#    DYLD_INSERT_LIBRARIES ...`), whoever asked. While several leases run, the
#    daemon may make the accessibility calls on a sim for a client inside that
#    sim's lease, and nothing else on a leased sim.
#    The stand-in daemon is a copy of python3 named `node`, at argent's path,
#    that runs one simctl call per connection (or, for `@connect PORT_FILE`,
#    opens a connection of its own and keeps it, as argent does to Metro; for
#    `@child SCRIPT ARG...`, starts `bash SCRIPT ARG...` as its child), with
#    the guard first on PATH and an earlier lease's token. The stand-in client
#    is a bash script; listener.py accepts connections and keeps them.
PYTHON=$(command -v python3) || fail 'python3 is needed for the argent daemon stand-in'
PYTHON=$(readlink -f "$PYTHON")
[[ $(head -c 2 "$PYTHON") != '#!' ]] || fail "python3 is a script, not an executable: $PYTHON"
mkdir -p "$TMP/py-bin" "$TMP/q9" "$TMP/q10"
cp "$PYTHON" "$TMP/py-bin/node"
SEAL_PKG=$TMP/seal/node_modules/@swmansion/argent
SEAL_SCRIPT=$SEAL_PKG/dist/tool-server.cjs
AX_SERVICE=$SEAL_PKG/bin/darwin/ax-service
OTHER_AX_SERVICE=$TMP/project/node_modules/@swmansion/argent/bin/darwin/ax-service
mkdir -p "${SEAL_SCRIPT%/*}" "${AX_SERVICE%/*}" "${OTHER_AX_SERVICE%/*}"
: >"$AX_SERVICE"
: >"$OTHER_AX_SERVICE"
: >"$SEAL_PKG/bin/darwin/simulator-server"
ln -s /bin/sh "$SEAL_PKG/bin/darwin/tvos-ax-service"
mkdir -p "$TMP/linked-ax"
ln -s "$AX_SERVICE" "$TMP/linked-ax/ax-service"
cat >"$SEAL_SCRIPT" <<'PY'
import os, socket, subprocess, sys, threading

own = []

def serve(conn):
    with conn:
        data = b""
        while not data.endswith(b"\n"):
            chunk = conn.recv(4096)
            if not chunk:
                return
            data += chunk
        args = data[:-1].decode().split("\x1f")
        if args[0] == "@connect":
            with open(args[1]) as port_file:
                own.append(socket.create_connection(("127.0.0.1", int(port_file.read()))))
            conn.sendall(b"0\n")
            return
        if args[0] == "@child":
            subprocess.Popen(["bash", *args[1:]])
            conn.sendall(b"0\n")
            return
        done = subprocess.run(["xcrun", "simctl", *args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        conn.sendall(b"%d\n" % done.returncode + done.stdout)

server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
server.bind(("127.0.0.1", 0))
server.listen(16)
with open(sys.argv[1] + ".tmp", "w") as port_file:
    port_file.write("%d\n" % server.getsockname()[1])
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
while True:
    conn, _ = server.accept()
    threading.Thread(target=serve, args=(conn,), daemon=True).start()
PY
cat >"$TMP/listener.py" <<'PY'
import os, socket, sys

server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
server.bind(("127.0.0.1", 0))
server.listen(16)
with open(sys.argv[1] + ".tmp", "w") as port_file:
    port_file.write("%d\n" % server.getsockname()[1])
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
held = []
while True:
    held.append(server.accept()[0])
PY
cat >"$TMP/argent-cli" <<'SH'
# argent-cli PORT_FILE ARG...: ask the daemon to run `xcrun simctl ARG...`;
# print what it printed and exit with its status.
port=$(cat "$1")
shift
exec 3<>"/dev/tcp/127.0.0.1/$port"
(IFS=$'\x1f' && printf '%s\n' "$*") >&3
IFS= read -r rc <&3
cat <&3
exit "$rc"
SH
cat >"$TMP/hold" <<'SH'
# hold PORT_FILE READY: open a connection to the port and keep it open;
# READY gets this process's PID.
exec 3<>"/dev/tcp/127.0.0.1/$(cat "$1")"
echo $$ >"$2.tmp"
mv "$2.tmp" "$2"
exec sleep 600
SH
# The lease's command: it runs each queued command file, as an agent's loop
# does, and starts each queued *.bg file in the background, where it stays a
# child of the command. With $START_DAEMON set, it first starts the daemon
# stand-in itself, as argent's client or MCP server does when none runs.
# lease_command Q
lease_command() {
  printf '%s\n' '
  q='"$1"'
  if [ -n "${START_DAEMON:-}" ]; then
    SIM_LEASE_TOKEN=0123456789abcdef0123456789abcdef "'"$TMP"'/py-bin/node" "'"$SEAL_SCRIPT"'" "$q/argent-port" >"$q/daemon.out" 2>&1 &
    echo $! >"$q/daemon.pid"
  fi
  echo "$SIM_UDID" >"$q/ready"
  while [ ! -e "$q/go" ]; do
    for f in "$q"/*.bg; do
      [ -e "$f" ] || continue
      mv "$f" "$f.run"
      bash "$f.run" &
      echo $! >>"'"$TMP"'/bg.pids"
    done
    for f in "$q"/*.cmd; do
      [ -e "$f" ] || continue
      n=${f%.cmd}
      mv "$f" "$n.run"
      bash "$n.run" >"$n.out" 2>&1
      echo $? >"$n.tmp"
      mv "$n.tmp" "$n.rc"
    done
    sleep 0.1
  done'
}
# start_lease Q: a real lease running lease_command Q. Sets LEASE_PID, LEASED,
# OTHER_POOL (the other pool sim) and LEASE_TOKEN.
start_lease() {
  local q=$1
  PATH=$GUARDED_PATH "$SIM_LEASE" run -- sh -c "$(lease_command "$q")" >"$q/lease.out" 2>&1 &
  LEASE_PID=$!
  for _ in $(seq 100); do
    [[ -e $q/ready ]] && break
    kill -0 "$LEASE_PID" 2>/dev/null || fail "a lease ended early: $(cat "$q/lease.out")"
    sleep 0.1
  done
  LEASED=$(cat "$q/ready") || fail "a lease did not start: $(cat "$q/lease.out")"
  OTHER_POOL=$IPHONE_2
  [[ $LEASED == "$IPHONE_1" ]] || OTHER_POOL=$IPHONE_1
  LEASE_TOKEN=$(jq -r .token "$TMP/state/pool-test-/leases/$LEASED")
}
# wait_for FILE: FILE appears within 10 s.
wait_for() {
  for _ in $(seq 100); do
    [[ -e $1 ]] && return 0
    sleep 0.1
  done
  fail "$1 did not appear"
}
# in_lease ARG...: argent's client, run by the lease's command (queue $Q),
# asks the daemon for `simctl ARG...`. Sets OUT and RC.
N=0
in_lease() {
  local cmd
  N=$((N + 1))
  printf -v cmd '%q ' bash "$TMP/argent-cli" "$Q/argent-port" "$@"
  printf '%s\n' "$cmd" >"$Q/$N.tmp"
  mv "$Q/$N.tmp" "$Q/$N.cmd"
  for _ in $(seq 200); do
    [[ -e $Q/$N.rc ]] && break
    sleep 0.1
  done
  [[ -e $Q/$N.rc ]] || fail "the lease's command did not run $*: $(cat "$Q/lease.out")"
  OUT=$(cat "$Q/$N.out")
  RC=$(cat "$Q/$N.rc")
}
# in_lease_bg COMMAND...: the lease's command starts COMMAND in the background
# (exec: its PID is the one recorded in bg.pids, and stopped by kill_bg).
in_lease_bg() {
  N=$((N + 1))
  printf 'exec %s\n' "$(printf '%q ' "$@")" >"$Q/$N.tmp"
  mv "$Q/$N.tmp" "$Q/$N.bg"
}
# from_outside ARG...: the same request, from a session outside any lease.
from_outside() {
  outside bash "$TMP/argent-cli" "$Q/argent-port" "$@"
}
# expect_77 WHAT: the last call was refused by the guard.
expect_77() {
  [[ $RC -eq 77 ]] || fail "$1 was not refused ($RC): $OUT"
  grep -q 'sim-lease-guard: refusing' <<<"$OUT" || fail "$1: no clear refusal message: $OUT"
}
end_lease() {
  touch "$Q/go"
  wait "$LEASE_PID" || fail "a lease failed: $(cat "$Q/lease.out")"
  LEASE_PID=
}
kill_bg() {
  local pids=()
  [[ -f $TMP/bg.pids ]] || return 0
  mapfile -t pids <"$TMP/bg.pids"
  stop "${pids[@]}"
  rm -f "$TMP/bg.pids"
}
DESCRIBE=(defaults write com.apple.Accessibility AutomationEnabled -bool true)
AX_READ=(defaults read com.apple.Accessibility IgnoreAXServerEntitlements)
AX_SPAWN=("$AX_SERVICE" --socket /tmp/argent-ax.sock --timeout 3600)
NATIVE_DEVTOOLS=(launchctl setenv DYLD_INSERT_LIBRARIES "$SEAL_PKG/dylibs/libArgentInjectionBootstrap.dylib")

# 9. The daemon is a child of the lease's command: the lease's own client
#    started it (argent's MCP server and client start it detached, but it
#    stays their child), with an earlier token than this lease's.
Q=$TMP/q9
fake_lease "$IPHONE_2" '{name: "pool-test-other", state: "running", token: "feedfacefeedfacefeedfacefeedface"}'
START_DAEMON=1 start_lease "$Q"
[[ $LEASED == "$IPHONE_1" ]] || fail "the lease did not take the free sim: $LEASED"
wait_for "$Q/argent-port"
DAEMON=$(cat "$Q/daemon.pid")
in_lease spawn "$LEASED" "${DESCRIBE[@]}"
[[ $RC -eq 0 ]] || fail "argent's describe was refused from inside the lease that started the daemon: $OUT"
CLIENT=$(grep -F $'\tsimctl spawn '"$LEASED"$'\tallowed: ' "$TMP/state/guard.log" | sed -n 's/.* for client PID \([0-9]*\) in this lease$/\1/p' | tail -n 1)
[[ -n $CLIENT && $CLIENT != "$DAEMON" ]] || fail "the call was not let through for a client other than the daemon: $(cat "$TMP/state/guard.log")"
# The daemon and its own children are not the lease's clients, though they
# are in the lease's process tree: a child of the daemon (as its
# simulator-server or ax-service are) holding a connection to it does not let
# the daemon's calls for an outside client through.
from_outside @child "$TMP/hold" "$Q/argent-port" "$TMP/daemon-child-held"
[[ $RC -eq 0 ]] || fail "the daemon did not start its child: $OUT"
wait_for "$TMP/daemon-child-held"
cat "$TMP/daemon-child-held" >>"$TMP/bg.pids"
from_outside spawn "$LEASED" "${DESCRIBE[@]}"
expect_refused "argent's describe for an outside client while a child of the daemon holds a connection to it"
kill_bg
end_lease
stop "$DAEMON"
DAEMON=
drop_fake_lease "$IPHONE_2"

# 10. The daemon runs outside any lease (started by a session before).
Q=$TMP/q10
env SIM_LEASE_TOKEN=0123456789abcdef0123456789abcdef PATH="$GUARDED_PATH" \
  "$TMP/py-bin/node" "$SEAL_SCRIPT" "$Q/argent-port" >"$TMP/daemon.out" 2>&1 &
DAEMON=$!
wait_for "$Q/argent-port"
start_lease "$Q"
: >"$XCRUN_TRACE"

# 10a. One lease: describe reaches the sim, and so does the devtools setup.
in_lease spawn "$LEASED" "${DESCRIBE[@]}"
[[ $RC -eq 0 ]] || fail "argent's describe from inside the only lease was refused: $OUT"
in_lease spawn "$LEASED" "${NATIVE_DEVTOOLS[@]}"
[[ $RC -eq 0 ]] || fail "argent's devtools setup on the only lease was refused: $OUT"

# 10b. Another lease runs too, as when the calls were refused.
fake_lease "$OTHER_POOL" '{name: "pool-test-other", state: "running", token: "feedfacefeedfacefeedfacefeedface"}'
in_lease spawn "$LEASED" "${DESCRIBE[@]}"
[[ $RC -eq 0 ]] || fail "argent's describe from inside a lease was refused while another lease runs: $OUT"
grep -qxF "simctl spawn $LEASED ${DESCRIBE[*]}" "$XCRUN_TRACE" || fail "argent's describe did not reach the leased sim"
grep -E $'\t'"$LEASE_TOKEN"$'\tpid=[0-9]+ ppid='"$DAEMON"$'\tsimctl spawn '"$LEASED"$'\tallowed: argent daemon '"$TMP/py-bin/node $SEAL_SCRIPT"' for client PID [0-9]+ in this lease$' \
  "$TMP/state/guard.log" >/dev/null || fail "the call let through is not logged with its client: $(cat "$TMP/state/guard.log")"
in_lease spawn "$LEASED" "${AX_SPAWN[@]}"
[[ $RC -eq 0 ]] || fail "argent's ax-service from inside a lease was refused while another lease runs: $OUT"
# ... but not for a client outside the lease (another session's daemon
# preparing every booted sim, or a stale UDID), not on the other lease's sim,
# not to erase it, and not on a protected sim even if a lease record names it.
from_outside spawn "$LEASED" "${NATIVE_DEVTOOLS[@]}"
expect_refused "argent's daemon on a lease's sim for a client outside it"
from_outside spawn "$LEASED" "${DESCRIBE[@]}"
expect_refused "argent's describe for a client outside the lease"
in_lease spawn "$OTHER_POOL" "${DESCRIBE[@]}"
expect_77 "argent's describe on another lease's sim"
in_lease erase "$LEASED"
expect_77 "argent's erase from inside the lease"
for udid in "$GBO" "$DUO_BASE"; do
  jq -n --arg udid "$udid" --argjson pid "$LEASE_PID" \
    '{udid: $udid, pid: $pid, name: "pool-test-iphone-1", state: "running", token: "0badc0de0badc0de0badc0de0badc0de"}' \
    >"$TMP/state/pool-test-/leases/$udid"
  in_lease spawn "$udid" "${DESCRIBE[@]}"
  expect_77 "argent on protected $udid"
  rm -f "$TMP/state/pool-test-/leases/$udid"
done

# 10c. With several leases live, a client inside the lease gets only the
#      accessibility calls (defaults read of the accessibility domain and
#      launchctl list too): not the devtools setup (launchctl setenv or
#      getenv), other programs (another binary of argent's package, a symlink
#      named ax-service, another package's ax-service), or other subcommands.
in_lease spawn "$LEASED" "${AX_READ[@]}"
[[ $RC -eq 0 ]] || fail "argent's defaults read of the accessibility domain was refused while another lease runs: $OUT"
in_lease spawn "$LEASED" launchctl list
[[ $RC -eq 0 ]] || fail "argent's launchctl list was refused while another lease runs: $OUT"
in_lease spawn "$LEASED" "${NATIVE_DEVTOOLS[@]}"
expect_77 "argent's devtools setup while another lease runs"
in_lease spawn "$LEASED" launchctl getenv DYLD_INSERT_LIBRARIES
expect_77 "argent's launchctl getenv while another lease runs"
in_lease spawn "$LEASED" "$SEAL_PKG/bin/darwin/simulator-server" ios --id "$LEASED"
expect_77 "another binary of argent's package while another lease runs"
in_lease spawn "$LEASED" "$SEAL_PKG/bin/darwin/tvos-ax-service" --socket /tmp/argent-ax.sock
expect_77 "a symlink named tvos-ax-service in argent's package while another lease runs"
in_lease spawn "$LEASED" "$TMP/linked-ax/ax-service" --socket /tmp/argent-ax.sock
expect_77 "a symlink named ax-service to argent's ax-service while another lease runs"
in_lease spawn "$LEASED" /bin/sh -c true
expect_77 'argent spawning another program while another lease runs'
in_lease spawn "$LEASED" "$OTHER_AX_SERVICE" --socket /tmp/argent-ax.sock
expect_77 "another argent package's ax-service while another lease runs"
in_lease uninstall "$LEASED" com.example.holder
expect_77 'argent uninstalling while another lease runs'

# 10d. Connections that are not a request to the daemon do not count: one
#      the daemon opens to a server inside the lease (as it does to Metro),
#      and one a process of the lease holds to a server the daemon also
#      talks to.
in_lease_bg "$PYTHON" "$TMP/listener.py" "$TMP/metro-port"
wait_for "$TMP/metro-port"
from_outside @connect "$TMP/metro-port"
[[ $RC -eq 0 ]] || fail "the daemon did not connect to the server in the lease: $OUT"
from_outside spawn "$LEASED" "${DESCRIBE[@]}"
expect_refused "argent's describe for an outside client while the daemon talks to a server in the lease"
"$PYTHON" "$TMP/listener.py" "$TMP/shared-port" &
echo $! >>"$TMP/bg.pids"
wait_for "$TMP/shared-port"
in_lease_bg bash "$TMP/hold" "$TMP/shared-port" "$TMP/shared-held"
wait_for "$TMP/shared-held"
from_outside @connect "$TMP/shared-port"
[[ $RC -eq 0 ]] || fail "the daemon did not connect to the shared server: $OUT"
from_outside spawn "$LEASED" "${DESCRIBE[@]}"
expect_refused "argent's describe for an outside client while the lease and the daemon talk to one server"

# 10e. A client of the lease holds a connection to the daemon open (an HTTP
#      keep-alive), while the daemon works for a client outside the lease:
#      only the accessibility calls can get through in that window.
in_lease_bg bash "$TMP/hold" "$Q/argent-port" "$TMP/client-held"
wait_for "$TMP/client-held"
for call in "shutdown $LEASED" "boot $LEASED" "uninstall $LEASED com.example.holder" \
  "rename $LEASED renamed" "spawn $LEASED ${NATIVE_DEVTOOLS[*]}" "spawn $OTHER_POOL ${DESCRIBE[*]}"; do
  read -r -a words <<<"$call"
  from_outside "${words[@]}"
  expect_refused "argent's $call for an outside client while a client of the lease holds a connection"
done
kill_bg

# A sim no lease holds is not guarded, for argent as for anyone: the call
# passes through, and nothing is logged as let through for argent.
in_lease spawn "$OTHER" "${DESCRIBE[@]}"
[[ $RC -eq 0 ]] || fail "argent on a sim no lease holds was refused: $OUT"
grep -qF $'\tsimctl spawn '"$OTHER"$'\t' "$TMP/state/guard.log" && fail "a call on a sim no lease holds was logged: $(cat "$TMP/state/guard.log")"
if grep -vE '^simctl list ' "$XCRUN_TRACE" |
  grep -vxF -e "simctl spawn $LEASED ${DESCRIBE[*]}" -e "simctl spawn $LEASED ${NATIVE_DEVTOOLS[*]}" \
    -e "simctl spawn $LEASED ${AX_SPAWN[*]}" -e "simctl spawn $LEASED ${AX_READ[*]}" \
    -e "simctl spawn $LEASED launchctl list" -e "simctl spawn $OTHER ${DESCRIBE[*]}" | grep -q .; then
  fail "a refused argent call reached xcrun: $(cat "$XCRUN_TRACE")"
fi
drop_fake_lease "$OTHER_POOL"
end_lease
grep -q 'refused 18 calls on this sim from outside the lease' "$Q/lease.out" ||
  fail "the release report miscounted refusals: $(grep refused "$Q/lease.out")"
stop "$DAEMON"
DAEMON=
[[ ! -s $FAKE/violations ]] || fail "a protected UDID was touched: $(cat "$FAKE/violations")"

echo 'guard test: PASS'
