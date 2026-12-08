#!/usr/bin/env bash
# Tests for the protected device set: the protected simulators live in their
# own `simctl --set` directory, so tools that only see the default set (even
# /usr/bin/xcrun, which the PATH guard cannot see) cannot reach them.
#
# Covers protect-migrate (dry run, refusal while a protected sim is not shut
# down, the move itself with backups, an idempotent rerun), protect-undo,
# building a Duo pool member by cloning the base Duo from the protected set
# (init --clone-from), the guard refusing the protected set to a leased command
# while a person outside any lease can still use it, and the boot cap counting
# active sims of the protected set.
#
# Runs against a fake xcrun whose device sets are real directories
# (SET/UDID/device.plist, here JSON), listed by scanning them as CoreSimulator
# does; a fake simslim and plutil. The sim-lease under test must call simslim
# through $FAKE_SIMSLIM; see tests/sim-lease-local.sh, or the flake's
# sim-lease-protected-set check.
# shellcheck disable=SC2016
set -euo pipefail

SIM_LEASE=${1:?usage: sim-lease-protected-set.sh /path/to/sim-lease}
GUARD=$(cd "$(dirname "$SIM_LEASE")" && pwd)
GBO=EDD04C40-B5A6-4135-A2BB-19444D4E00B4
DUO_BASE=E1C0D127-94F5-4FF6-B9D8-400507B67947
OTHER=33333333-3333-4333-8333-333333333333
IPHONE_RUNTIME=com.apple.CoreSimulator.SimRuntime.iOS-27-2
DUO_RUNTIME=com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4
IPHONE_TYPE=com.apple.CoreSimulator.SimDeviceType.iPhone-17
DUO_TYPE=com.apple.CoreSimulator.SimDeviceType.iPhone-Duo
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/state" "$TMP/fake/apps"
DEFAULT_SET=$TMP/CoreSimulator/Devices
PROTECTED_SET=$TMP/CoreSimulator/ProtectedDevices
BACKUPS=$TMP/backups
export SIM_LEASE_DEFAULT_SET=$DEFAULT_SET
export SIM_LEASE_PROTECTED_SET=$PROTECTED_SET
export SIM_LEASE_BACKUP_DIR=$BACKUPS
export SIM_LEASE_PREFIX=pool-test-
export SIM_LEASE_STATE_DIR=$TMP/state
export SIM_LEASE_POLL_INTERVAL=0.2
export SIM_LEASE_POOL_SIZE=1
export SIM_LEASE_DUO_POOL_SIZE=1
unset SIM_LEASE_DEVICE_TYPE SIM_LEASE_RUNTIME SIM_LEASE_MAX_BOOTED SIM_LEASE_PROTECTED_UDIDS
unset SIM_LEASE_TOKEN SIM_UDID
export XCRUN_TRACE=$TMP/trace
export FAKE=$TMP/fake
export FAKE_PROTECTED="$GBO $DUO_BASE"
export FAKE_SIMSLIM=$TMP/bin/simslim

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[[ -x $GUARD/xcrun && -x $GUARD/simctl ]] || fail "no guard shims next to $SIM_LEASE"

# The real xcrun stand-in. `--set PATH` selects a device set (default:
# $SIM_LEASE_DEFAULT_SET); each call is traced with its set's directory name.
# A call on a protected UDID in the default set, other than a list, is a
# violation: after the move nothing may reach them there.
cat >"$TMP/bin/xcrun" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
exec 7>>"$FAKE/devices.lock"
flock 7
[[ ${1:-} == simctl ]] || { echo "unexpected xcrun $*" >&2; exit 99; }
shift
set_dir=$SIM_LEASE_DEFAULT_SET
if [[ ${1:-} == --set ]]; then
  set_dir=$2
  shift 2
elif [[ ${1:-} == --set=* ]]; then
  set_dir=${1#--set=}
  shift
fi
# simctl creates a set directory it is pointed at.
mkdir -p "$set_dir"
set_dir=$(cd -P "$set_dir" && pwd -P)
printf '%s: simctl %s\n' "${set_dir##*/}" "$*" >>"$XCRUN_TRACE"
sub=${1:-}
shift || true
meta() { printf '%s/%s/device.plist' "$set_dir" "${1^^}"; }
need() { [[ -f $(meta "$1") ]] || { echo "Invalid device: $1" >&2; exit 148; }; }
set_field() {
  jq --arg k "$2" --arg v "$3" '.[$k] = $v' "$(meta "$1")" >"$(meta "$1").tmp"
  mv "$(meta "$1").tmp" "$(meta "$1")"
}
state_of() { jq -r .state "$(meta "$1")"; }
new_udid() {
  local h
  h=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n' | tr a-f A-F)
  printf '%s-%s-%s-%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:12:4}" "${h:16:4}" "${h:20:12}"
}
if [[ $sub != list && ${set_dir##*/} == "${SIM_LEASE_DEFAULT_SET##*/}" ]]; then
  for p in $FAKE_PROTECTED; do
    if [[ " ${*^^} " == *" $p "* ]]; then
      echo "simctl $sub $*" >>"$FAKE/violations"
      echo "fake: refusing to touch protected $p in the default set" >&2
      exit 98
    fi
  done
fi
case $sub in
  list)
    case "$*" in
      'devicetypes --json')
        jq -n --arg i "$IPHONE_TYPE" --arg d "$DUO_TYPE" \
          '{devicetypes: [{name: "iPhone 17", identifier: $i}, {name: "iPhone Duo", identifier: $d}]}'
        ;;
      'runtimes --json')
        jq -n --arg ir "$IPHONE_RUNTIME" --arg dr "$DUO_RUNTIME" --arg i "$IPHONE_TYPE" --arg d "$DUO_TYPE" \
          '{runtimes: [
            {isAvailable: true, platform: "iOS", version: "27.2", name: "iOS 27.2", identifier: $ir,
              supportedDeviceTypes: [{identifier: $i}]},
            {isAvailable: true, platform: "iOS", version: "27.2", name: "iOS 27.2", identifier: $dr,
              supportedDeviceTypes: [{identifier: $d}]}]}'
        ;;
      'devices --json' | 'devices booted --json')
        booted=
        [[ $* == *booted* ]] && booted=1
        # Test hooks. FAKE_WRONG: the protected set lists that UDID as
        # Creating, so a copy into it fails verification. FAKE_BOOT_WHEN_COPIED:
        # the default set lists that UDID as Booted once a copy of it exists in
        # the protected set, as if someone booted it during the move.
        wrong='' boot_copied=''
        if [[ -n ${FAKE_WRONG:-} && -e $SIM_LEASE_PROTECTED_SET && $set_dir -ef $SIM_LEASE_PROTECTED_SET ]]; then
          wrong=$FAKE_WRONG
        fi
        if [[ -n ${FAKE_BOOT_WHEN_COPIED:-} && $set_dir -ef $SIM_LEASE_DEFAULT_SET &&
          -d $SIM_LEASE_PROTECTED_SET/${FAKE_BOOT_WHEN_COPIED^^} ]]; then
          boot_copied=$FAKE_BOOT_WHEN_COPIED
        fi
        shopt -s nullglob
        files=("$set_dir"/*/device.plist)
        { ((${#files[@]} == 0)) || cat "${files[@]}"; } |
          jq -s --arg booted "$booted" --arg wrong "$wrong" --arg bc "$boot_copied" \
            --arg empty "${FAKE_EMPTY_TYPE:-}" '
          map(if $wrong != "" and .UDID == $wrong then .state = "Creating" else . end |
            if $bc != "" and .UDID == $bc then .state = "Booted" else . end |
            if $empty != "" and .UDID == $empty then .deviceType = "" else . end) |
          map(select($booted == "" or .state == "Booted")) | group_by(.runtime) |
          map({key: .[0].runtime, value: map({name, udid: .UDID, state, isAvailable: (if has("isAvailable") then .isAvailable else true end),
            deviceTypeIdentifier: .deviceType})}) | {devices: from_entries}'
        ;;
      *) echo "unexpected simctl list $*" >&2; exit 99 ;;
    esac
    ;;
  create)
    udid=$(new_udid)
    mkdir -p "$set_dir/$udid/data"
    jq -n --arg u "$udid" --arg n "$1" --arg t "$2" --arg r "$3" \
      '{UDID: $u, name: $n, deviceType: $t, runtime: $r, state: "Shutdown"}' >"$(meta "$udid")"
    echo "$udid"
    ;;
  clone)
    need "$1"
    [[ $(state_of "$1") == Shutdown ]] || { echo "Unable to clone device in current state: $(state_of "$1")" >&2; exit 149; }
    # A test hook: clone misbehaves and prints the source UDID, creating nothing.
    [[ -z ${FAKE_CLONE_RETURNS_SOURCE:-} ]] || { printf '%s\n' "${1^^}"; exit 0; }
    udid=$(new_udid)
    cp -R "$set_dir/${1^^}" "$set_dir/$udid"
    set_field "$udid" UDID "$udid"
    set_field "$udid" name "$2"
    echo "$udid"
    ;;
  boot) need "$1"; set_field "$1" state Booted ;;
  shutdown) need "$1"; set_field "$1" state Shutdown ;;
  bootstatus) need "$1"; [[ $(state_of "$1") == Booted ]] || set_field "$1" state Booted ;;
  delete) need "$1"; rm -rf "${set_dir:?}/${1^^}" ;;
  erase) need "$1" ;;
  listapps) need "$1"; echo '{"com.apple.mobilesafari": {}}' ;;
  install | launch | openurl | uninstall | keychain | ui | io | spawn | terminate) need "$1" ;;
  *) echo "unexpected simctl $sub $*" >&2; exit 99 ;;
esac
SH

cat >"$TMP/bin/plutil" <<'SH'
#!/usr/bin/env bash
cat "${!#}"
SH

cat >"$TMP/bin/simslim" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'simslim %s\n' "$*" >>"$XCRUN_TRACE"
case $1 in
  on | verify | off) exit 0 ;;
  status) echo '{"managedDisabled": 0}' ;;
  *) echo "unexpected simslim $*" >&2; exit 99 ;;
esac
SH
# A broken simctl in front of the fake, for the guard's own listing: with
# STUB_LIST=fail a list exits 1, with STUB_LIST=garbage it prints no JSON.
# Every other call goes to the fake.
mkdir -p "$TMP/stub"
cat >"$TMP/stub/xcrun" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [[ $arg == list ]]; then
    case ${STUB_LIST:-} in
      fail) echo 'stub: simctl list failed' >&2; exit 1 ;;
      garbage) echo 'not json'; exit 0 ;;
    esac
    break
  fi
done
exec "$FAKE_BIN/xcrun" "$@"
SH
chmod +x "$TMP/bin/xcrun" "$TMP/bin/plutil" "$TMP/bin/simslim" "$TMP/stub/xcrun"
export FAKE_BIN=$TMP/bin
export IPHONE_RUNTIME DUO_RUNTIME IPHONE_TYPE DUO_TYPE
# The fake is the "real" xcrun (as /usr/bin/xcrun); the guard goes in front
# only where a test says so, as a profile install puts it.
export PATH=$TMP/bin:$PATH
GUARDED_PATH=$GUARD:$PATH

# add_device SET UDID NAME TYPE RUNTIME: a shut-down device with some data.
add_device() {
  mkdir -p "$1/$2/data"
  echo "data of $3" >"$1/$2/data/marker"
  jq -n --arg u "$2" --arg n "$3" --arg t "$4" --arg r "$5" \
    '{UDID: $u, name: $n, deviceType: $t, runtime: $r, state: "Shutdown"}' >"$1/$2/device.plist"
}
add_device "$DEFAULT_SET" "$GBO" "GBO Wallet VM-test" "$IPHONE_TYPE" "$IPHONE_RUNTIME"
add_device "$DEFAULT_SET" "$DUO_BASE" "iPhone Duo" "$DUO_TYPE" "$DUO_RUNTIME"
add_device "$DEFAULT_SET" "$OTHER" "My own iPhone" "$IPHONE_TYPE" "$IPHONE_RUNTIME"
: >"$XCRUN_TRACE"

# set_state SET UDID STATE: what CoreSimulator would report (a person booted it).
set_state() {
  jq --arg s "$3" '.state = $s' "$1/$2/device.plist" >"$1/$2/device.plist.tmp"
  mv "$1/$2/device.plist.tmp" "$1/$2/device.plist"
}

# listed SET UDID: the set's simctl listing shows UDID. Called on the fake
# directly, as /usr/bin/xcrun would be.
listed() {
  xcrun simctl --set "$1" list devices --json |
    jq -e --arg u "$2" 'any(.devices[][]; .udid == $u)' >/dev/null
}
# default_listed UDID: the default set's listing, without --set.
default_listed() {
  xcrun simctl list devices --json | jq -e --arg u "$1" 'any(.devices[][]; .udid == $u)' >/dev/null
}

# snapshot: every file under both sets and the backups, with contents.
snapshot() {
  local dir
  for dir in CoreSimulator backups; do
    [[ ! -d $TMP/$dir ]] || (cd "$TMP" && find "$dir" -type f | sort | xargs -r md5sum)
  done
}

# run_cmd CMD...: run CMD, capture its output in OUT and status in RC.
run_cmd() {
  set +e
  OUT=$("$@" 2>&1)
  RC=$?
  set -e
}

# by_hand ARG...: `xcrun simctl ARG...` from a shell outside any lease, with
# the guard first on PATH. Sets OUT and RC.
by_hand() {
  run_cmd env -u SIM_LEASE_TOKEN PATH="$GUARDED_PATH" xcrun simctl "$@"
}

# expect_refused TEXT WHAT: the last run_cmd failed, saying TEXT.
expect_refused() {
  [[ $RC -ne 0 ]] || fail "$2 was not refused: $OUT"
  grep -qF -- "$1" <<<"$OUT" || fail "$2: no '$1' in: $OUT"
}
# expect_ok TEXT WHAT: the last run_cmd succeeded, saying TEXT.
expect_ok() {
  [[ $RC -eq 0 ]] || fail "$2 failed: $OUT"
  grep -qF -- "$1" <<<"$OUT" || fail "$2: no '$1' in: $OUT"
}

# 1. Before the move, the default set (any xcrun, even by absolute path) sees both.
default_listed "$GBO" || fail "GBO not in the default set before the move"
default_listed "$DUO_BASE" || fail "base Duo not in the default set before the move"

# 1b. While the protected sims are still in the default set (before the move,
#     or after protect-undo), a keyword erase or delete that would reach one
#     is refused, by hand too, in any case. One that would miss them passes.
for call in "erase all" "delete all" "delete ALL"; do
  # shellcheck disable=SC2086 # the call's words
  by_hand $call
  [[ $RC -eq 77 ]] || fail "default-set '$call' with protected sims there not refused ($RC): $OUT"
done
by_hand erase booted
[[ $RC -ne 77 ]] || fail "'erase booted' refused though no protected sim is booted: $OUT"
set_state "$DEFAULT_SET" "$GBO" Booted
for call in "erase booted" "delete BOOTED"; do
  # shellcheck disable=SC2086 # the call's words
  by_hand $call
  [[ $RC -eq 77 ]] || fail "default-set '$call' with GBO booted not refused ($RC): $OUT"
done
set_state "$DEFAULT_SET" "$GBO" Shutdown
by_hand delete unavailable
[[ $RC -ne 77 ]] || fail "'delete unavailable' refused though every protected sim is available: $OUT"
jq '.isAvailable = false' "$DEFAULT_SET/$DUO_BASE/device.plist" >"$TMP/meta" && mv "$TMP/meta" "$DEFAULT_SET/$DUO_BASE/device.plist"
by_hand delete unavailable
[[ $RC -eq 77 ]] || fail "'delete unavailable' with the base Duo unavailable not refused ($RC): $OUT"
jq 'del(.isAvailable)' "$DEFAULT_SET/$DUO_BASE/device.plist" >"$TMP/meta" && mv "$TMP/meta" "$DEFAULT_SET/$DUO_BASE/device.plist"
[[ -e $DEFAULT_SET/$GBO && -e $DEFAULT_SET/$DUO_BASE ]] || fail "a keyword call removed a protected sim"
[[ ! -e $FAKE/violations ]] || fail "protected sim touched in the default set: $(cat "$FAKE/violations")"

# 2. Dry run: says what it would do, changes nothing, does not even create the set.
before=$(snapshot)
run_cmd "$SIM_LEASE" protect-migrate --dry-run
[[ $RC -eq 0 ]] || fail "protect-migrate --dry-run failed: $OUT"
grep -q "would move $GBO" <<<"$OUT" || fail "dry run does not name GBO: $OUT"
grep -q "would move $DUO_BASE" <<<"$OUT" || fail "dry run does not name the base Duo: $OUT"
grep -qF "$PROTECTED_SET" <<<"$OUT" || fail "dry run does not name the protected set: $OUT"
[[ $(snapshot) == "$before" ]] || fail "dry run changed files"
[[ ! -e $PROTECTED_SET ]] || fail "dry run created the protected set"

# 3. A protected sim that is not shut down: refused, nothing moved.
set_state "$DEFAULT_SET" "$GBO" Booted
before=$(snapshot)
run_cmd "$SIM_LEASE" protect-migrate
[[ $RC -ne 0 ]] || fail "protect-migrate moved a booted protected sim: $OUT"
grep -q "$GBO is Booted" <<<"$OUT" || fail "no clear refusal for a booted sim: $OUT"
[[ $(snapshot) == "$before" ]] || fail "a refused migrate changed files"
[[ ! -d $PROTECTED_SET/$GBO && ! -d $PROTECTED_SET/$DUO_BASE ]] || fail "a refused migrate copied a sim"
set_state "$DEFAULT_SET" "$GBO" Shutdown

# 3b. Failure paths, each leaving every original in the default set untouched.
reset_after_failure() {
  rm -rf "$PROTECTED_SET"
  [[ -f $DEFAULT_SET/$GBO/data/marker && -f $DEFAULT_SET/$DUO_BASE/data/marker ]] ||
    fail "$1 lost an original from the default set"
  [[ ! -e $FAKE/violations ]] || fail "$1 touched a protected sim in the default set"
}
# The copy does not verify in the target set: remove the copy, keep the original.
run_cmd env FAKE_WRONG="$GBO" "$SIM_LEASE" protect-migrate
[[ $RC -ne 0 ]] || fail "a migrate with a bad copy reported success: $OUT"
grep -q "not '" <<<"$OUT" || fail "no verify-mismatch message: $OUT"
[[ ! -e $PROTECTED_SET/$GBO ]] || fail "a mismatched copy of $GBO was kept"
reset_after_failure "a verify mismatch"
# A listing with an empty field (here the device type) cannot verify anything:
# stop, even though source and copy would list alike.
run_cmd env FAKE_EMPTY_TYPE="$GBO" "$SIM_LEASE" protect-migrate
[[ $RC -ne 0 ]] || fail "a migrate verified a listing with an empty field: $OUT"
[[ ! -e $PROTECTED_SET/$GBO ]] || fail "a copy was kept though its listing had an empty field"
reset_after_failure "an empty listing field"
# Backing up the original fails: remove the copy, keep the original.
: >"$TMP/notadir"
run_cmd env SIM_LEASE_BACKUP_DIR="$TMP/notadir/sub" "$SIM_LEASE" protect-migrate
[[ $RC -ne 0 ]] || fail "a migrate with a failed backup reported success: $OUT"
grep -q "back up $GBO" <<<"$OUT" || fail "no backup-failure message: $OUT"
[[ ! -e $PROTECTED_SET/$GBO ]] || fail "a copy was kept after a failed backup"
[[ -z $(find "$PROTECTED_SET" -name '.*.partial' 2>/dev/null) ]] || fail "a .partial was left after a failed backup"
reset_after_failure "a failed backup"
# The sim is booted after it is copied but before it is removed: keep both.
run_cmd env FAKE_BOOT_WHEN_COPIED="$GBO" "$SIM_LEASE" protect-migrate
[[ $RC -ne 0 ]] || fail "a migrate reported success though a sim booted mid-move: $OUT"
grep -q "$GBO is Booted" <<<"$OUT" || fail "no booted-after-copy message: $OUT"
[[ ! -e $PROTECTED_SET/$GBO ]] || fail "the copy of a re-booted $GBO was kept"
reset_after_failure "a booted sim mid-move"
# A sim found in both sets (an interrupted earlier move): refuse, touch neither.
mkdir -p "$PROTECTED_SET"
cp -a "$DEFAULT_SET/$GBO" "$PROTECTED_SET/$GBO"
run_cmd "$SIM_LEASE" protect-migrate
[[ $RC -ne 0 ]] || fail "a migrate with $GBO in both sets reported success: $OUT"
grep -q "$GBO is in both" <<<"$OUT" || fail "no in-both-sets message: $OUT"
[[ -f $PROTECTED_SET/$GBO/data/marker ]] || fail "the in-both refusal removed the protected copy"
reset_after_failure "an in-both-sets refusal"

# 4. The move, with the guard first on PATH (as a profile install puts it):
#    copy, verify, back up, then remove from the default set. A stale .partial
#    left by an interrupted run is cleared, not treated as the device.
mkdir -p "$PROTECTED_SET"
mkdir -p "$PROTECTED_SET/.$GBO.partial"
run_cmd env PATH="$GUARDED_PATH" "$SIM_LEASE" protect-migrate
[[ $RC -eq 0 ]] || fail "protect-migrate failed: $OUT"
for udid in "$GBO" "$DUO_BASE"; do
  [[ ! -e $DEFAULT_SET/$udid ]] || fail "$udid is still in the default set"
  [[ -f $PROTECTED_SET/$udid/data/marker ]] || fail "$udid data did not move"
  listed "$PROTECTED_SET" "$udid" || fail "$udid not listed in the protected set"
  ! default_listed "$udid" || fail "the default set still lists $udid"
  backup=$(sed -n "s/^sim-lease: backup of $udid: //p" <<<"$OUT")
  [[ -n $backup && -f $backup && $backup == "$BACKUPS"/* ]] || fail "no backup path printed for $udid: $OUT"
  tar -tzf "$backup" | grep -qx "$udid/data/marker" || fail "backup of $udid lacks its data"
done
[[ $(jq -r .runtime "$PROTECTED_SET/$DUO_BASE/device.plist") == "$DUO_RUNTIME" ]] || fail "runtime changed"
[[ $(jq -r .name "$PROTECTED_SET/$GBO/device.plist") == "GBO Wallet VM-test" ]] || fail "name changed"
[[ -f $PROTECTED_SET/device_set.plist ]] || fail "no device_set.plist in the protected set"
[[ -z $(find "$PROTECTED_SET" "$DEFAULT_SET" -maxdepth 1 -name '.*.partial') ]] || fail "a stale .partial was left"
default_listed "$OTHER" || fail "the move touched another sim"
[[ ! -e $FAKE/violations ]] || fail "protected sim touched in the default set: $(cat "$FAKE/violations")"

# 5. Idempotent: a rerun finds both moved and changes nothing.
before=$(snapshot)
run_cmd "$SIM_LEASE" protect-migrate
[[ $RC -eq 0 ]] || fail "protect-migrate rerun failed: $OUT"
grep -q "$GBO is already in the protected set" <<<"$OUT" || fail "rerun does not say GBO is moved: $OUT"
[[ $(snapshot) == "$before" ]] || fail "rerun changed files"

# 6. The guard. A person outside any lease uses the protected set by hand.
for call in "boot $GBO" "install $GBO /tmp/Wallet.app" "launch $GBO nl.example.wallet" \
  "openurl $GBO https://example.org" "shutdown $GBO"; do
  # shellcheck disable=SC2086 # the call's words
  run_cmd env -u SIM_LEASE_TOKEN PATH="$GUARDED_PATH" xcrun simctl --set "$PROTECTED_SET" $call
  [[ $RC -eq 0 ]] || fail "by-hand 'simctl --set PROTECTED $call' refused: $OUT"
done
grep -q "^ProtectedDevices: simctl boot $GBO\$" "$XCRUN_TRACE" || fail "by-hand boot did not reach simctl"
# Even by hand, erase and delete of a protected UDID are refused, so a person
# cannot wipe or delete one by mistake.
for sub in erase delete; do
  run_cmd env -u SIM_LEASE_TOKEN PATH="$GUARDED_PATH" xcrun simctl --set "$PROTECTED_SET" "$sub" "$GBO"
  [[ $RC -eq 77 ]] || fail "by-hand '$sub' of a protected UDID not refused ($RC): $OUT"
  [[ -e $PROTECTED_SET/$GBO ]] || fail "a refused $sub still removed $GBO"
done
# A keyword target would include the protected sims: refused on the protected
# set, by hand too, in any case. GBO is booted by hand, so booted names it.
by_hand --set "$PROTECTED_SET" boot "$GBO"
[[ $RC -eq 0 ]] || fail "by-hand boot of GBO on the protected set failed: $OUT"
for call in "delete all" "delete unavailable" "erase all" "erase ALL" "delete UNAVAILABLE" \
  "erase booted" "delete booted" "delete BOOTED"; do
  # shellcheck disable=SC2086 # the call's words
  run_cmd env -u SIM_LEASE_TOKEN PATH="$GUARDED_PATH" xcrun simctl --set "$PROTECTED_SET" $call
  [[ $RC -eq 77 ]] || fail "by-hand 'simctl --set PROTECTED $call' not refused ($RC): $OUT"
done
[[ -e $PROTECTED_SET/$GBO && -e $PROTECTED_SET/$DUO_BASE ]] || fail "a keyword erase or delete removed a protected sim"
by_hand --set "$PROTECTED_SET" shutdown "$GBO"
# With the protected sims moved out, a keyword call on the default set passes.
by_hand delete all
[[ $RC -ne 77 ]] || fail "default-set 'delete all' refused though no protected sim is there: $OUT"
# The guard cannot tell whether a keyword would reach a protected sim when its
# own listing of the set fails or is not JSON: it refuses the keyword erase or
# delete then, and lets other calls through. (No protected sim is in the
# default set now, so only that failure can cause the refusal.)
stubbed() {
  local mode=$1
  shift
  run_cmd env -u SIM_LEASE_TOKEN STUB_LIST="$mode" PATH="$GUARD:$TMP/stub:$PATH" xcrun simctl "$@"
}
stubbed fail delete unavailable
[[ $RC -eq 77 ]] || fail "'delete unavailable' let through though the set could not be listed ($RC): $OUT"
: >"$XCRUN_TRACE"
stubbed fail shutdown all
[[ $RC -ne 77 ]] || fail "'shutdown all' refused because the set could not be listed: $OUT"
grep -q '^Devices: simctl shutdown all$' "$XCRUN_TRACE" || fail "'shutdown all' did not reach simctl"
stubbed garbage delete all
[[ $RC -eq 77 ]] || fail "'delete all' let through though the set listing was not JSON ($RC): $OUT"
# A keyword call on a third device set is checked against that set: one that
# holds a protected sim is refused, though the default set holds none.
THIRD=$TMP/CoreSimulator/ThirdDevices
add_device "$THIRD" "$GBO" "GBO Wallet VM-test" "$IPHONE_TYPE" "$IPHONE_RUNTIME"
by_hand --set "$THIRD" delete all
[[ $RC -eq 77 ]] || fail "'delete all' on a third set holding a protected sim not refused ($RC): $OUT"
[[ -e $THIRD/$GBO ]] || fail "a refused keyword delete removed $GBO from the third set"
rm -rf "$THIRD"
# The default set: protected UDIDs are still refused, for everyone.
run_cmd env -u SIM_LEASE_TOKEN PATH="$GUARDED_PATH" xcrun simctl boot "$GBO"
[[ $RC -eq 77 ]] || fail "default-set boot of a protected UDID not refused ($RC): $OUT"
grep -q "simctl --set" <<<"$OUT" && fail "the refusal message leaks the set path: $OUT"

# The protected set is recognized however its --set path is written. Inside a
# lease any use of it is refused before anything runs, so a non-protected,
# non-leased target shows the set alone is what the guard recognizes.
NP=99999999-9999-4999-8999-999999999999
link=$TMP/protected-link
ln -snf "$PROTECTED_SET" "$link"
recognized() {
  run_cmd env SIM_LEASE_TOKEN=x PATH="$GUARDED_PATH" xcrun simctl --set "$1" boot "$NP"
  [[ $RC -eq 77 ]] || fail "protected-set spelling '$1' not recognized as the protected set ($RC): $OUT"
}
recognized "$PROTECTED_SET"
recognized "$PROTECTED_SET/"
recognized "$PROTECTED_SET/../${PROTECTED_SET##*/}"
recognized "${PROTECTED_SET%/*}/./${PROTECTED_SET##*/}"
recognized "$link"
if [[ -e ${PROTECTED_SET,,} && ${PROTECTED_SET,,} != "$PROTECTED_SET" && ${PROTECTED_SET,,} -ef $PROTECTED_SET ]]; then
  recognized "${PROTECTED_SET,,}" # a case variant, on a case-insensitive filesystem
fi
# A leading ~, expanded against HOME. The guard gets it literally.
mkdir -p "$TMP/home/PD"
# shellcheck disable=SC2088
run_cmd env SIM_LEASE_TOKEN=x HOME="$TMP/home" SIM_LEASE_PROTECTED_SET="$TMP/home/PD" PATH="$GUARDED_PATH" \
  xcrun simctl --set '~/PD' boot "$NP"
[[ $RC -eq 77 ]] || fail "a ~ --set path not recognized as the protected set ($RC): $OUT"
# A spelling that is not the protected set is not refused on its account.
recognized_not() {
  run_cmd env SIM_LEASE_TOKEN=x PATH="$GUARDED_PATH" xcrun simctl --set "$1" boot "$NP"
  [[ $RC -ne 77 ]] || fail "spelling '$1' wrongly taken for the protected set: $OUT"
}
recognized_not "$DEFAULT_SET"

# 7. A leased command may not touch the protected set, however the path is
#    written and with any extra --set, but its own status listing of the set is
#    allowed. The lease is a real one: init the iPhone pool, then run.
"$SIM_LEASE" init >/dev/null 2>&1 || fail "init of the iPhone pool failed"
cat >"$TMP/leased.sh" <<'SH'
#!/usr/bin/env bash
# Each line prints the statuses of its calls.
p=$SIM_LEASE_PROTECTED_SET
# A mutation of the protected set, written three ways: all refused (77).
for set in "$p" "$p/" "$p/../ProtectedDevices"; do
  xcrun simctl --set "$set" boot EDD04C40-B5A6-4135-A2BB-19444D4E00B4 >/dev/null 2>&1; printf '%s ' $?
done
# The protected set followed by a harmless second --set: still refused (a
# non-protected target, so only the set check can refuse it).
xcrun simctl --set="$p" --set "$SIM_LEASE_STATE_DIR/elsewhere" boot 99999999-9999-4999-8999-999999999999 \
  >/dev/null 2>&1
printf '%s ' $?
# A read-only listing of the protected set is allowed, so status can count it.
simctl --set "$p" list devices --json >/dev/null 2>&1; printf '%s ' $?
# Its own sim, in the default set, still works.
xcrun simctl launch "$SIM_UDID" com.example.app >/dev/null 2>&1; printf '%s\n' $?
SH
chmod +x "$TMP/leased.sh"
: >"$XCRUN_TRACE"
run_cmd "$SIM_LEASE" run -- "$TMP/leased.sh"
[[ $RC -eq 0 ]] || fail "leased run failed: $OUT"
grep -qx '77 77 77 77 0 0' <<<"$OUT" || fail "leased protected-set guarding is wrong: $OUT"
if grep -q '^ProtectedDevices: simctl \(boot\|launch\)' "$XCRUN_TRACE"; then
  fail "a leased mutation reached the protected set: $(cat "$XCRUN_TRACE")"
fi
grep -q 'protected device set' "$TMP/state/guard.log" || fail "refusal not logged"

# 8. The boot cap counts active sims of the protected set: a person's booted
#    GBO there takes one of the slots.
xcrun simctl --set "$PROTECTED_SET" boot "$GBO"
run_cmd "$SIM_LEASE" status
grep -q '^Active (not Shutdown): 1 ' <<<"$OUT" || fail "protected-set boot not counted: $OUT"
grep -q "^  GBO Wallet VM-test $GBO PROTECTED SET (never touched)\$" <<<"$OUT" ||
  fail "status does not report the booted protected sim: $OUT"
# With a cap of one, a run waits for it.
run_cmd env SIM_LEASE_MAX_BOOTED=1 timeout 3 "$SIM_LEASE" run -- true
[[ $RC -ne 0 ]] || fail "a run started past the cap"
grep -q 'boot limit reached (1/1)' <<<"$OUT" || fail "a run did not wait for the cap: $OUT"
xcrun simctl --set "$PROTECTED_SET" shutdown "$GBO"

# 9. A Duo pool member built from the base Duo, read from the protected set:
#    cloned there, then moved into the default set under its new UDID.
: >"$XCRUN_TRACE"
run_cmd env PATH="$GUARDED_PATH" "$SIM_LEASE" init --device duo --clone-from "$DUO_BASE"
[[ $RC -eq 0 ]] || fail "init --device duo --clone-from failed: $OUT"
duo=$(xcrun simctl list devices --json | jq -r '[.devices[][] | select(.name == "pool-test-duo-1") | .udid] | .[0] // empty')
[[ -n $duo && $duo != "$DUO_BASE" ]] || fail "no pool-test-duo-1 in the default set: $OUT"
[[ $(jq -r .runtime "$DEFAULT_SET/$duo/device.plist") == "$DUO_RUNTIME" ]] || fail "clone has the wrong runtime"
[[ $(jq -r .deviceType "$DEFAULT_SET/$duo/device.plist") == "$DUO_TYPE" ]] || fail "clone has the wrong device type"
grep -qx 'data of iPhone Duo' "$DEFAULT_SET/$duo/data/marker" || fail "pool-test-duo-1 is not a clone of the base"
grep -q "^ProtectedDevices: simctl clone $DUO_BASE pool-test-duo-1\$" "$XCRUN_TRACE" || fail "not cloned inside the protected set"
! grep -q ': simctl create' "$XCRUN_TRACE" || fail "--clone-from created a sim instead"
[[ ! -e $PROTECTED_SET/$duo ]] || fail "the clone was left in the protected set"
mapfile -t protected_dirs < <(find "$PROTECTED_SET" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)
[[ ${protected_dirs[*]} == "$DUO_BASE $GBO" ]] || fail "protected set holds ${protected_dirs[*]}"
listed "$PROTECTED_SET" "$DUO_BASE" || fail "the base Duo left the protected set"
grep -q "simslim on $duo" "$XCRUN_TRACE" || fail "the clone was not slimmed"
# A rerun finds the member and clones nothing.
: >"$XCRUN_TRACE"
"$SIM_LEASE" init --device duo --clone-from "$DUO_BASE" >/dev/null 2>&1 || fail "init --clone-from rerun failed"
! grep -q 'simctl clone' "$XCRUN_TRACE" || fail "rerun cloned again"
# The source must be in the protected set, and shut down.
xcrun simctl delete "$duo"
run_cmd "$SIM_LEASE" init --device duo --clone-from "$OTHER"
expect_refused "$OTHER is not in the protected set" "clone from outside the protected set"
set_state "$PROTECTED_SET" "$DUO_BASE" Booted
run_cmd "$SIM_LEASE" init --device duo --clone-from "$DUO_BASE"
expect_refused "$DUO_BASE is Booted" "clone of a booted base"
set_state "$PROTECTED_SET" "$DUO_BASE" Shutdown
# A clone that prints its base's own UDID must not lead to removing the base.
# The base here is not protected, so only the same-UDID check can stop it.
SPARE=55555555-5555-4555-8555-555555555555
add_device "$PROTECTED_SET" "$SPARE" "spare base" "$IPHONE_TYPE" "$IPHONE_RUNTIME"
run_cmd env SIM_LEASE_PREFIX=pool-clone- FAKE_CLONE_RETURNS_SOURCE=1 "$SIM_LEASE" init --pool-size 1 --clone-from "$SPARE"
expect_refused "source UDID $SPARE" "a clone that printed its base's UDID"
[[ -f $PROTECTED_SET/$SPARE/data/marker ]] || fail "the base $SPARE was removed after its clone printed its UDID"
! default_listed "$SPARE" || fail "the base $SPARE was copied into the default set"
rm -rf "${PROTECTED_SET:?}/$SPARE"
# Without --clone-from, init still creates a missing member.
: >"$XCRUN_TRACE"
"$SIM_LEASE" init --device duo >/dev/null 2>&1 || fail "init --device duo failed"
grep -q 'Devices: simctl create pool-test-duo-1' "$XCRUN_TRACE" || fail "plain init did not create"

# 10. Undo: back to the default set, same order, refused while one is booted.
set_state "$PROTECTED_SET" "$DUO_BASE" Booted
before=$(snapshot)
run_cmd "$SIM_LEASE" protect-undo
expect_refused "$DUO_BASE is Booted" "undo moved a booted sim"
[[ $(snapshot) == "$before" ]] || fail "a refused undo changed files"
set_state "$PROTECTED_SET" "$DUO_BASE" Shutdown
before=$(snapshot)
run_cmd "$SIM_LEASE" protect-undo --dry-run
expect_ok "would move $GBO" "undo dry run"
[[ $(snapshot) == "$before" ]] || fail "undo dry run changed files"
run_cmd "$SIM_LEASE" protect-undo
[[ $RC -eq 0 ]] || fail "protect-undo failed: $OUT"
for udid in "$GBO" "$DUO_BASE"; do
  [[ ! -e $PROTECTED_SET/$udid ]] || fail "$udid is still in the protected set"
  default_listed "$udid" || fail "$udid is not back in the default set"
  [[ -f $DEFAULT_SET/$udid/data/marker ]] || fail "$udid data did not come back"
  grep -q "^sim-lease: backup of $udid: $BACKUPS/" <<<"$OUT" || fail "no undo backup for $udid: $OUT"
done
run_cmd "$SIM_LEASE" protect-undo
expect_ok "$GBO is already in the default set" "undo rerun"
# Back in the default set, they are covered by the keyword rule again.
by_hand erase all
[[ $RC -eq 77 ]] || fail "'erase all' after protect-undo not refused ($RC): $OUT"
[[ ! -e $FAKE/violations ]] || fail "protected sim touched in the default set: $(cat "$FAKE/violations")"

echo 'protected-set test: PASS'
