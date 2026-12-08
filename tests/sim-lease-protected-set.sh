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
# (SET/UDID/device.plist, here JSON), and which behaves like CoreSimulatorService
# as seen on a Mac: it scans a set once, when the set is first opened, and from
# then on knows only the devices that were there and those it creates, clones
# or deletes itself. A folder copied into an open set is not listed until the
# service restarts (fake_restart). A fake simslim and plutil. The sim-lease under test must call simslim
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
TMP=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/state" "$TMP/fake/apps"
# A HOME of its own, with SIM_LEASE_DEFAULT_SET and SIM_LEASE_PROTECTED_SET
# unset: sim-lease uses the sets under HOME, as on a Mac. The fake's real
# default set is that same folder, reached by every call without --set.
export HOME=$TMP/home
CS=$HOME/Library/Developer/CoreSimulator
DEFAULT_SET=$CS/Devices
PROTECTED_SET=$CS/ProtectedDevices
BACKUPS=$TMP/backups
unset SIM_LEASE_DEFAULT_SET SIM_LEASE_PROTECTED_SET
export SIM_LEASE_BACKUP_DIR=$BACKUPS
export FAKE_REAL_DEFAULT=$DEFAULT_SET FAKE_PROTECTED_SET=$PROTECTED_SET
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

# The real xcrun stand-in. `--set PATH` selects a device set; a call without
# it goes to the real default set ($FAKE_REAL_DEFAULT), whatever
# SIM_LEASE_DEFAULT_SET says. Each call is traced with its set's directory name.
# A call on a protected UDID in the default set, other than a list or a delete,
# is a violation: nothing may reach them there. sim-lease deletes each one from
# the default set once its copy is listed in the protected set; those deletes
# are logged in $FAKE/protected-deletes.
cat >"$TMP/bin/xcrun" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
exec 7>>"$FAKE/devices.lock"
flock 7
[[ ${1:-} == simctl ]] || { echo "unexpected xcrun $*" >&2; exit 99; }
shift
set_dir=$FAKE_REAL_DEFAULT plain=1
if [[ ${1:-} == --set ]]; then
  set_dir=$2 plain=0
  shift 2
elif [[ ${1:-} == --set=* ]]; then
  set_dir=${1#--set=} plain=0
  shift
fi
# simctl creates a set directory it is pointed at.
mkdir -p "$set_dir"
set_dir=$(cd -P "$set_dir" && pwd -P)
printf '%s: simctl %s\n' "${set_dir##*/}" "$*" >>"$XCRUN_TRACE"
sub=${1:-}
shift || true
meta() { printf '%s/%s/device.plist' "$set_dir" "${1^^}"; }
# The service opens a set on first use: it writes the set's index and records
# the devices whose folders are there, with their details. That record is all
# it lists later: a device whose folder was removed behind its back is still
# listed, from the record. The real default set addressed without --set and
# the same folder addressed with --set are kept apart (the service may hold
# two views of it), so sim-lease must address it as other tools do.
if [[ $plain == 1 ]]; then
  known_list=$FAKE/opened/_real_default
else
  known_list=$FAKE/opened/${set_dir//\//_}
fi
if [[ ! -f $known_list ]]; then
  mkdir -p "$FAKE/opened" "$known_list.d"
  [[ -e $set_dir/device_set.plist ]] || echo '<plist version="1.0"><dict/></plist>' >"$set_dir/device_set.plist"
  for dir in "$set_dir"/*/; do
    dir=${dir%/}
    [[ -f $dir/device.plist ]] || continue
    printf '%s\n' "${dir##*/}"
    cp "$dir/device.plist" "$known_list.d/${dir##*/}"
  done >"$known_list"
fi
known() { grep -qixF -- "$1" "$known_list"; }
remember() {
  printf '%s\n' "${1^^}" >>"$known_list"
  cp "$set_dir/${1^^}/device.plist" "$known_list.d/${1^^}"
}
forget() {
  grep -vixF -- "$1" "$known_list" >"$known_list.tmp" || true
  mv "$known_list.tmp" "$known_list"
  rm -f "$known_list.d/${1^^}"
}
need() { known "$1" && [[ -f $(meta "$1") ]] || { echo "Invalid device: $1" >&2; exit 148; }; }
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
if [[ $sub != list && $set_dir -ef $FAKE_REAL_DEFAULT ]]; then
  for p in $FAKE_PROTECTED; do
    if [[ " ${*^^} " == *" $p "* ]]; then
      if [[ $sub == delete ]]; then
        echo "$p" >>"$FAKE/protected-deletes"
        continue
      fi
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
        # Test hooks. FAKE_WRONG: every set but the default lists that UDID as
        # Creating, so a copy of it fails verification. FAKE_BOOT_WHEN_COPIED:
        # the default set lists that UDID as Booted once a copy of it exists
        # elsewhere under CoreSimulator (a staging set or the protected set), as
        # if someone booted it during the move.
        # More hooks. FAKE_WRONG_DEFAULT: the real default set lists the device
        # of that name as Creating. FAKE_LOSE_MARKERS: a listing removes
        # data/marker from every staging copy and every data folder being
        # filled, as a copy that lost a file would look.
        wrong='' boot_copied='' wrong_default=''
        if [[ -n ${FAKE_WRONG:-} ]] && ! [[ $set_dir -ef $FAKE_REAL_DEFAULT ]]; then
          wrong=$FAKE_WRONG
        fi
        if [[ -n ${FAKE_WRONG_DEFAULT:-} && $set_dir -ef $FAKE_REAL_DEFAULT ]]; then
          wrong_default=$FAKE_WRONG_DEFAULT
        fi
        if [[ -n ${FAKE_BOOT_WHEN_COPIED:-} && $set_dir -ef $FAKE_REAL_DEFAULT ]]; then
          for dir in "${FAKE_REAL_DEFAULT%/*}"/*/"${FAKE_BOOT_WHEN_COPIED^^}" \
            "${FAKE_REAL_DEFAULT%/*}"/.*/"${FAKE_BOOT_WHEN_COPIED^^}"; do
            [[ -d $dir && ! $dir -ef $FAKE_REAL_DEFAULT/${FAKE_BOOT_WHEN_COPIED^^} ]] && boot_copied=$FAKE_BOOT_WHEN_COPIED
          done
        fi
        if [[ -n ${FAKE_LOSE_MARKERS:-} ]]; then
          rm -f "${FAKE_REAL_DEFAULT%/*}"/.sim-lease-staging.*/*/data/marker \
            "${set_dir%/*}"/.sim-lease-staging.*/*/data/marker "$set_dir"/*/.data.partial/marker
        fi
        files=()
        while IFS= read -r udid; do
          if [[ -f $set_dir/$udid/device.plist ]]; then
            files+=("$set_dir/$udid/device.plist")
          elif [[ -f $known_list.d/$udid ]]; then
            files+=("$known_list.d/$udid")
          fi
        done <"$known_list"
        { ((${#files[@]} == 0)) || cat "${files[@]}"; } |
          jq -s --arg booted "$booted" --arg wrong "$wrong" --arg bc "$boot_copied" \
            --arg empty "${FAKE_EMPTY_TYPE:-}" --arg wd "$wrong_default" '
          map(if $wrong != "" and .UDID == $wrong then .state = "Creating" else . end |
            if $wd != "" and .name == $wd then .state = "Creating" else . end |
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
    # A test hook: create misbehaves and prints this UDID, creating nothing.
    [[ -z ${FAKE_CREATE_PRINTS:-} ]] || { printf '%s\n' "$FAKE_CREATE_PRINTS"; exit 0; }
    udid=$(new_udid)
    mkdir -p "$set_dir/$udid/data"
    jq -n --arg u "$udid" --arg n "$1" --arg t "$2" --arg r "$3" \
      '{UDID: $u, name: $n, deviceType: $t, runtime: $r, state: "Shutdown"}' >"$(meta "$udid")"
    remember "$udid"
    echo "$udid"
    ;;
  clone)
    need "$1"
    [[ $(state_of "$1") == Shutdown ]] || { echo "Unable to clone device in current state: $(state_of "$1")" >&2; exit 149; }
    udid=$(new_udid)
    cp -R "$set_dir/${1^^}" "$set_dir/$udid"
    set_field "$udid" UDID "$udid"
    set_field "$udid" name "$2"
    remember "$udid"
    echo "$udid"
    ;;
  boot) need "$1"; set_field "$1" state Booted ;;
  shutdown) need "$1"; set_field "$1" state Shutdown ;;
  bootstatus) need "$1"; [[ $(state_of "$1") == Booted ]] || set_field "$1" state Booted ;;
  delete)
    need "$1"
    [[ $(state_of "$1") == Shutdown ]] || { echo "Unable to delete device in current state: $(state_of "$1")" >&2; exit 149; }
    # A test hook: the delete reports success but does nothing.
    [[ ${FAKE_DELETE_NOOP:-} != "${1^^}" ]] || exit 0
    rm -rf "${set_dir:?}/${1^^}"
    forget "$1"
    ;;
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
# cp with --reflink=always made to fail (FAKE_REFLINK=0) or to succeed as a
# plain copy (FAKE_REFLINK=1; --reflink=never, as a reflink of a large sparse
# file can be slow), so both copy paths run on any filesystem. Each
# reflink copy that succeeds is logged in $FAKE/reflinks.
REAL_CP=$(command -v cp)
export REAL_CP
cat >"$TMP/bin/cp" <<'SH'
#!/usr/bin/env bash
args=() reflink=0
for arg in "$@"; do
  if [[ $arg == --reflink=always ]]; then
    reflink=1
  else
    args+=("$arg")
  fi
done
((reflink)) || exec "$REAL_CP" "$@"
case ${FAKE_REFLINK:-} in
  0) echo 'cp: failed to clone: Operation not supported' >&2; exit 1 ;;
  1) "$REAL_CP" --reflink=never "${args[@]}" || exit ;;
  *) "$REAL_CP" "$@" || exit ;;
esac
echo "$*" >>"$FAKE/reflinks"
dst=${args[-1]}
# FAKE_REFLINK_DROP_UNDER: a clone made under that folder loses its data/marker.
if [[ -n ${FAKE_REFLINK_DROP_UNDER:-} && $dst == "$FAKE_REFLINK_DROP_UNDER"/* ]]; then
  find "$dst" -name marker -delete
fi
# FAKE_CLONE_COSTS: the "clone" takes as much space as a full copy (a silent
# fallback), as the stubbed df then reports.
if [[ -n ${FAKE_CLONE_COSTS:-} ]]; then
  used=$(du -sk --apparent-size "$dst")
  echo "${used%%[[:space:]]*}" >>"$FAKE/df-consumed"
fi
SH
# df reporting FAKE_DF_FREE_KIB KiB free (less what FAKE_CLONE_COSTS consumed)
# on every filesystem, when set. Each call is logged in $FAKE/df-calls.
REAL_DF=$(command -v df)
export REAL_DF
cat >"$TMP/bin/df" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$FAKE/df-calls"
out=$("$REAL_DF" "$@") || exit
if [[ -z ${FAKE_DF_FREE_KIB:-} ]]; then
  printf '%s\n' "$out"
  exit 0
fi
consumed=0
if [[ -f $FAKE/df-consumed ]]; then
  while read -r kib; do consumed=$((consumed + kib)); done <"$FAKE/df-consumed"
fi
read -r fs blocks used _ capacity mount_point <<<"$(tail -n 1 <<<"$out")"
printf '%s\n%s %s %s %s %s %s\n' "$(head -n 1 <<<"$out")" "$fs" "$blocks" "$used" \
  "$((FAKE_DF_FREE_KIB - consumed))" "$capacity" "$mount_point"
SH
chmod +x "$TMP/bin/xcrun" "$TMP/bin/plutil" "$TMP/bin/simslim" "$TMP/stub/xcrun" "$TMP/bin/cp" "$TMP/bin/df"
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

# fake_restart: CoreSimulatorService restarts (a reboot, or a log out and in):
# every set is scanned again when next opened.
fake_restart() {
  rm -rf "$FAKE/opened"
}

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
  for dir in home/Library/Developer/CoreSimulator backups; do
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

# 1c. A rehearsal, as the docs give it: SIM_LEASE_DEFAULT_SET and
#     SIM_LEASE_PROTECTED_SET point at throwaway sets, and a throwaway sim is
#     made protected. The real protected sims are in the real default set
#     right now, so anything that reached the real sets would move them.
#     Nothing in the real sets may change.
real_state() {
  (cd "$CS" && find . -type f | LC_ALL=C sort | xargs -r md5sum)
  cat "$FAKE/opened/_real_default" "$FAKE/protected-deletes" 2>/dev/null || true
}
R=$TMP/rehearsal
mkdir -p "$R/ThrowDevices"
A=$(xcrun simctl --set "$R/ThrowDevices" create rehearsal-base "$IPHONE_TYPE" "$IPHONE_RUNTIME")
echo 'data of rehearsal-base' >"$R/ThrowDevices/$A/data/marker"
real_before=$(real_state)
rehearse() {
  local default=$1 protected=$2
  shift 2
  run_cmd env SIM_LEASE_DEFAULT_SET="$default" SIM_LEASE_PROTECTED_SET="$protected" \
    SIM_LEASE_BACKUP_DIR="$TMP/rehearsal-backups" SIM_LEASE_PROTECTED_UDIDS="$A" PATH="$GUARDED_PATH" "$SIM_LEASE" "$@"
}
rehearse "$R/ThrowDevices" "$R/ThrowProtected" protect-migrate
[[ $RC -eq 0 ]] || fail "the rehearsal migrate failed: $OUT"
grep -q "$GBO is in neither set" <<<"$OUT" || fail "the rehearsal migrate saw the real GBO: $OUT"
listed "$R/ThrowProtected" "$A" || fail "the rehearsal migrate did not move the throwaway sim"
! listed "$R/ThrowDevices" "$A" || fail "the rehearsal migrate left the throwaway sim in its first set"
grep -qx 'data of rehearsal-base' "$R/ThrowProtected/$A/data/marker" || fail "the throwaway sim lost its data"
[[ $(real_state) == "$real_before" ]] || fail "the rehearsal migrate touched the real sets"
# init --clone-from works on the real default set, so it refuses to run
# while SIM_LEASE_DEFAULT_SET points elsewhere.
rehearse "$R/ThrowDevices" "$R/ThrowProtected" init --clone-from "$A"
expect_refused "SIM_LEASE_DEFAULT_SET" "init --clone-from with SIM_LEASE_DEFAULT_SET set"
[[ $(real_state) == "$real_before" ]] || fail "init --clone-from with SIM_LEASE_DEFAULT_SET set touched the real sets"
# Undo into a set the service has never opened: placed, then finished.
rehearse "$R/Back" "$R/ThrowProtected" protect-undo
expect_ok "restart CoreSimulatorService" "the rehearsal undo's first run"
rehearse "$R/Back" "$R/ThrowProtected" protect-undo
[[ $RC -eq 0 ]] || fail "the rehearsal undo's second run failed: $OUT"
listed "$R/Back" "$A" || fail "the rehearsal undo did not bring the throwaway sim back"
! listed "$R/ThrowProtected" "$A" || fail "the rehearsal undo left the throwaway sim in the protected set"
[[ $(real_state) == "$real_before" ]] || fail "the rehearsal undo touched the real sets"
# A delete that reports success while the set still lists the original:
# stop, and say so.
run_cmd env FAKE_DELETE_NOOP="$A" SIM_LEASE_DEFAULT_SET="$R/Back" SIM_LEASE_PROTECTED_SET="$R/ThrowProtected2" \
  SIM_LEASE_BACKUP_DIR="$TMP/rehearsal-backups" SIM_LEASE_PROTECTED_UDIDS="$A" "$SIM_LEASE" protect-migrate
expect_refused "still lists $A" "a migrate whose delete left the original listed"
[[ $(real_state) == "$real_before" ]] || fail "the rehearsal touched the real sets"
rm -rf "$R" "$TMP/rehearsal-backups"

# 1d. Copies and backups take no extra space where the filesystem can clone
#     (APFS clonefile on a Mac, reflinks elsewhere). Otherwise a full copy is
#     made only if it fits with 1 GiB to spare, which is checked for every copy
#     and backup before anything is copied. A throwaway sim holding an 8 TiB
#     sparse file tells the paths apart: a full copy of it never fits.
S=$TMP/space
mkdir -p "$S/Devices"
A2=$(xcrun simctl --set "$S/Devices" create space-base "$IPHONE_TYPE" "$IPHONE_RUNTIME")
truncate -s 8T "$S/Devices/$A2/data/huge"
echo 'data of space-base' >"$S/Devices/$A2/data/marker"
space_run() {
  run_cmd timeout 300 env SIM_LEASE_DEFAULT_SET="$S/Devices" SIM_LEASE_PROTECTED_SET="$S/Protected" \
    SIM_LEASE_BACKUP_DIR="$S/backups" SIM_LEASE_PROTECTED_UDIDS="$A2" "$SIM_LEASE" "$@"
}
space_untouched() {
  listed "$S/Devices" "$A2" || fail "$1 moved the sim"
  [[ ! -e $S/Protected && -z $(find "$S/backups" -mindepth 1 2>/dev/null) ]] || fail "$1 copied or backed up something"
  [[ -z $(find "$S" -maxdepth 1 -name '.sim-lease-staging.*') ]] || fail "$1 left a staging set"
}
space_moved() {
  [[ $RC -eq 0 ]] || fail "$1 failed: $OUT"
  grep -q "cloning $S/Devices/$A2" <<<"$OUT" || fail "$1 did not clone: $OUT"
  { listed "$S/Protected" "$A2" && ! listed "$S/Devices" "$A2"; } || fail "$1 did not move the sim"
  backup=$(sed -n "s/^sim-lease: backup of $A2: //p" <<<"$OUT")
  [[ -d $backup && -f $backup/data/marker ]] || fail "$1: the backup is not a clone of the folder: $OUT"
}
if [[ $(uname) == Darwin ]]; then
  # The test folder is on the same volume as everything else here: if it is
  # APFS, everything is cloned; if not, the full copy does not fit.
  space_run protect-migrate --dry-run
  if grep -q "would clone $S/Devices/$A2" <<<"$OUT"; then
    space_run protect-migrate
    space_moved "a migrate that can clone"
  else
    expect_ok "not enough free space" "a dry run whose full copy does not fit"
    space_run protect-migrate
    expect_refused "not enough free space" "a migrate whose full copy does not fit"
    space_untouched "a migrate whose full copy does not fit"
  fi
else
  FAKE_REFLINK=0 space_run protect-migrate --dry-run
  expect_ok "not enough free space" "a dry run whose full copy does not fit"
  grep -q "would copy $S/Devices/$A2 in full" <<<"$OUT" || fail "the dry run does not say it would copy in full: $OUT"
  space_untouched "a dry run"
  FAKE_REFLINK=0 space_run protect-migrate
  expect_refused "not enough free space" "a migrate whose full copy does not fit"
  space_untouched "a migrate whose full copy does not fit"
  : >"$FAKE/reflinks"
  FAKE_REFLINK=1 space_run protect-migrate --dry-run
  expect_ok "would clone $S/Devices/$A2" "a dry run that can clone"
  space_untouched "a dry run"
  FAKE_REFLINK=1 space_run protect-migrate
  space_moved "a migrate that can clone"
  [[ -s $FAKE/reflinks ]] || fail "no copy used a reflink"
  # A small sim where no clone is possible: copied in full, as it fits, and
  # backed up as a tarball.
  A3=$(xcrun simctl --set "$S/Devices" create small-base "$IPHONE_TYPE" "$IPHONE_RUNTIME")
  echo 'data of small-base' >"$S/Devices/$A3/data/marker"
  run_cmd env FAKE_REFLINK=0 SIM_LEASE_DEFAULT_SET="$S/Devices" SIM_LEASE_PROTECTED_SET="$S/Protected3" \
    SIM_LEASE_BACKUP_DIR="$S/backups3" SIM_LEASE_PROTECTED_UDIDS="$A3" "$SIM_LEASE" protect-migrate
  [[ $RC -eq 0 ]] || fail "a full copy that fits failed: $OUT"
  grep -q "copying $S/Devices/$A3 in full" <<<"$OUT" || fail "a migrate that cannot clone did not copy in full: $OUT"
  listed "$S/Protected3" "$A3" || fail "a full copy that fits did not move the sim"
  backup=$(sed -n "s/^sim-lease: backup of $A3: //p" <<<"$OUT")
  { [[ $backup == *.tar.gz ]] && tar -tzf "$backup" | grep -qx "$A3/data/marker"; } ||
    fail "a migrate that cannot clone did not back up as a tarball: $OUT"

  # The sums, with df stubbed to report a chosen free space. With no clone
  # possible, a copy and a tarball of the same size land on one volume, and
  # 1 GiB must be left over.
  B4=$(xcrun simctl --set "$S/Devices" create space-sum "$IPHONE_TYPE" "$IPHONE_RUNTIME")
  truncate -s 600M "$S/Devices/$B4/data/big"
  echo 'data of space-sum' >"$S/Devices/$B4/data/marker"
  size=$(du -sk --apparent-size "$S/Devices/$B4")
  size=${size%%[[:space:]]*}
  sum_run() {
    : >"$FAKE/df-calls"
    run_cmd env FAKE_REFLINK=0 FAKE_DF_FREE_KIB="$1" SIM_LEASE_DEFAULT_SET="$S/Devices" \
      SIM_LEASE_PROTECTED_SET="$S/Protected4" SIM_LEASE_BACKUP_DIR="$S/backups4" \
      SIM_LEASE_PROTECTED_UDIDS="$B4" "$SIM_LEASE" protect-migrate
    [[ -s $FAKE/df-calls ]] || fail "sim-lease did not use the stubbed df"
  }
  sum_run $((size + 1048576 + size / 2))
  expect_refused "not enough free space" "a copy that fits with a backup that does not"
  listed "$S/Devices" "$B4" || fail "a refused migrate moved the sim"
  sum_run $((2 * size + 524288))
  expect_refused "not enough free space" "a copy and backup that fit without 1 GiB to spare"
  listed "$S/Devices" "$B4" || fail "a refused migrate moved the sim"
  sum_run $((2 * size + 1048576 + 65536))
  [[ $RC -eq 0 ]] || fail "a copy and backup that fit with 1 GiB to spare failed: $OUT"
  listed "$S/Protected4" "$B4" || fail "a copy and backup that fit did not move the sim"

  # A clone backup that lost a file: stop, keep the original, leave no backup.
  B5=$(xcrun simctl --set "$S/Devices" create clone-backup "$IPHONE_TYPE" "$IPHONE_RUNTIME")
  echo 'data of clone-backup' >"$S/Devices/$B5/data/marker"
  run_cmd env FAKE_REFLINK=1 FAKE_REFLINK_DROP_UNDER="$S/backups5" SIM_LEASE_DEFAULT_SET="$S/Devices" \
    SIM_LEASE_PROTECTED_SET="$S/Protected5" SIM_LEASE_BACKUP_DIR="$S/backups5" \
    SIM_LEASE_PROTECTED_UDIDS="$B5" "$SIM_LEASE" protect-migrate
  expect_refused "cannot back up $B5" "a clone backup that lost a file"
  listed "$S/Devices" "$B5" || fail "a migrate with a bad backup moved the sim"
  [[ -z $(find "$S/backups5" -mindepth 1 2>/dev/null) ]] || fail "a bad clone backup was left behind"

  # A "clone" that took as much space as a full copy (cp -c falling back
  # without saying so): stop, keep the original.
  B6=$(xcrun simctl --set "$S/Devices" create clone-costs "$IPHONE_TYPE" "$IPHONE_RUNTIME")
  head -c $((80 * 1048576)) /dev/urandom >"$S/Devices/$B6/data/blob"
  sync # ZFS, for one, reports new blocks to du only once they are written out
  : >"$FAKE/df-consumed"
  run_cmd env FAKE_REFLINK=1 FAKE_CLONE_COSTS=1 FAKE_DF_FREE_KIB=$((100 * 1048576)) SIM_LEASE_DEFAULT_SET="$S/Devices" \
    SIM_LEASE_PROTECTED_SET="$S/Protected6" SIM_LEASE_BACKUP_DIR="$S/backups6" \
    SIM_LEASE_PROTECTED_UDIDS="$B6" "$SIM_LEASE" protect-migrate
  expect_refused "not a clone" "a clone that took the space of a full copy"
  listed "$S/Devices" "$B6" || fail "a migrate whose clone was a full copy moved the sim"
  [[ ! -e $S/Protected6 && -z $(find "$S" -maxdepth 1 -name '.sim-lease-staging.*') ]] ||
    fail "a migrate whose clone was a full copy left a copy behind"
  rm -f "$FAKE/df-consumed"
fi
rm -rf "$S"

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

# 3b. Failure paths, each leaving every original in the default set untouched
#     and listed, and no staging set behind. Each is followed by a service
#     restart, as a person would do before retrying, since a failed attempt
#     may have opened the protected set.
staging_left() {
  local dir
  for dir in "$CS"/.sim-lease-staging.*; do
    [[ -e $dir ]] && return 0
  done
  return 1
}
reset_after_failure() {
  ! staging_left || fail "$1 left a staging set behind"
  rm -rf "$PROTECTED_SET"
  fake_restart
  [[ -f $DEFAULT_SET/$GBO/data/marker && -f $DEFAULT_SET/$DUO_BASE/data/marker ]] ||
    fail "$1 lost an original from the default set"
  { default_listed "$GBO" && default_listed "$DUO_BASE"; } || fail "$1 left an original unlisted"
  [[ ! -e $FAKE/violations && ! -e $FAKE/protected-deletes ]] || fail "$1 touched a protected sim in the default set"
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
reset_after_failure "a failed backup"
# The sim is booted after it is copied but before it is removed: keep both.
run_cmd env FAKE_BOOT_WHEN_COPIED="$GBO" "$SIM_LEASE" protect-migrate
[[ $RC -ne 0 ]] || fail "a migrate reported success though a sim booted mid-move: $OUT"
grep -q "$GBO is Booted" <<<"$OUT" || fail "no booted-after-copy message: $OUT"
[[ ! -e $PROTECTED_SET/$GBO ]] || fail "the copy of a re-booted $GBO was kept"
reset_after_failure "a booted sim mid-move"
# A copy that lost a file, though it lists the same: stop.
run_cmd env FAKE_LOSE_MARKERS=1 "$SIM_LEASE" protect-migrate
expect_refused "same files" "a migrate whose copy lost a file"
[[ ! -e $PROTECTED_SET ]] || fail "a copy that lost a file was kept"
reset_after_failure "a copy that lost a file"
# An existing protected-set path is replaced only if it holds nothing but a
# set index: anything else stays, and the move stops.
mkdir -p "$PROTECTED_SET"
echo 'keep me' >"$PROTECTED_SET/notes.txt"
run_cmd "$SIM_LEASE" protect-migrate
expect_refused "notes.txt" "a migrate onto a protected-set path holding other files"
grep -qx 'keep me' "$PROTECTED_SET/notes.txt" || fail "the move removed a file it does not own"
reset_after_failure "a protected-set path holding other files"
# A sim found in both sets (an interrupted earlier move): refuse, touch neither.
mkdir -p "$PROTECTED_SET"
cp -a "$DEFAULT_SET/$GBO" "$PROTECTED_SET/$GBO"
run_cmd "$SIM_LEASE" protect-migrate
[[ $RC -ne 0 ]] || fail "a migrate with $GBO in both sets reported success: $OUT"
grep -q "$GBO is in both" <<<"$OUT" || fail "no in-both-sets message: $OUT"
[[ -f $PROTECTED_SET/$GBO/data/marker ]] || fail "the in-both refusal removed the protected copy"
reset_after_failure "an in-both-sets refusal"

# 4. The move, with the guard first on PATH (as a profile install puts it):
#    copy into a staging set and verify there, back up, rename the staging set
#    to the protected set and verify it lists them, then delete each original
#    from the default set through simctl. Both sets stay open throughout, as
#    on a Mac where the default set always is. A staging set left by an
#    interrupted run is removed.
default_listed "$GBO" || fail "the default set is not open before the move"
mkdir -p "$CS/.sim-lease-staging.stale/$GBO"
run_cmd env PATH="$GUARDED_PATH" "$SIM_LEASE" protect-migrate
[[ $RC -eq 0 ]] || fail "protect-migrate failed: $OUT"
for udid in "$GBO" "$DUO_BASE"; do
  [[ ! -e $DEFAULT_SET/$udid ]] || fail "$udid is still in the default set"
  [[ -f $PROTECTED_SET/$udid/data/marker ]] || fail "$udid data did not move"
  listed "$PROTECTED_SET" "$udid" || fail "$udid not listed in the protected set"
  ! default_listed "$udid" || fail "the default set still lists $udid"
  backup=$(sed -n "s/^sim-lease: backup of $udid: //p" <<<"$OUT")
  [[ -n $backup && -e $backup && $backup == "$BACKUPS"/* ]] || fail "no backup path printed for $udid: $OUT"
  if [[ -d $backup ]]; then
    [[ -f $backup/data/marker ]] || fail "the backup folder of $udid lacks its data"
  else
    tar -tzf "$backup" | grep -qx "$udid/data/marker" || fail "backup of $udid lacks its data"
  fi
done
[[ $(jq -r .runtime "$PROTECTED_SET/$DUO_BASE/device.plist") == "$DUO_RUNTIME" ]] || fail "runtime changed"
[[ $(jq -r .name "$PROTECTED_SET/$GBO/device.plist") == "GBO Wallet VM-test" ]] || fail "name changed"
[[ -f $PROTECTED_SET/device_set.plist ]] || fail "no device_set.plist in the protected set"
! staging_left || fail "a staging set was left behind"
default_listed "$OTHER" || fail "the move touched another sim"
[[ ! -e $FAKE/violations ]] || fail "protected sim touched in the default set: $(cat "$FAKE/violations")"
[[ $(sort "$FAKE/protected-deletes" | tr '\n' ' ') == "$(printf '%s\n' "$DUO_BASE" "$GBO" | sort | tr '\n' ' ')" ]] ||
  fail "the originals were not each deleted once through simctl: $(cat "$FAKE/protected-deletes" 2>/dev/null)"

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
THIRD=$CS/ThirdDevices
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
p=$FAKE_PROTECTED_SET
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

# 7b. A command inside a lease may not move the protected sims or clone from
#     them: a move ends in sim-lease's own delete, past the guard.
for cmd in protect-migrate protect-undo "protect-undo --dry-run" "init --device duo --clone-from $DUO_BASE"; do
  # shellcheck disable=SC2086 # the command's words
  run_cmd env SIM_LEASE_TOKEN=0123456789abcdef0123456789abcdef "$SIM_LEASE" $cmd
  expect_refused "inside a sim-lease lease" "'sim-lease $cmd' with a lease token"
done
run_cmd "$SIM_LEASE" run -- "$SIM_LEASE" protect-undo
expect_refused "inside a sim-lease lease" "protect-undo run by a leased command"
[[ ! -e $DEFAULT_SET/$GBO && ! -e $DEFAULT_SET/$DUO_BASE && ! -e $BACKUPS/protect-undo.pending ]] ||
  fail "a leased protect-undo placed something"
{ listed "$PROTECTED_SET" "$GBO" && listed "$PROTECTED_SET" "$DUO_BASE"; } || fail "a leased protect-undo moved something"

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

# 9. A Duo pool member built from the base Duo in the protected set. simctl
#    cannot clone across sets, and a folder copied into the open default set
#    would not be listed, so init creates the member there through simctl
#    (listed at once) and fills its data folder from the base. Nothing in the
#    protected set changes.
: >"$XCRUN_TRACE"
protected_before=$(cd "$PROTECTED_SET" && find . -type f | LC_ALL=C sort | xargs md5sum)
run_cmd env PATH="$GUARDED_PATH" "$SIM_LEASE" init --device duo --clone-from "$DUO_BASE"
[[ $RC -eq 0 ]] || fail "init --device duo --clone-from failed: $OUT"
duo=$(xcrun simctl list devices --json | jq -r '[.devices[][] | select(.name == "pool-test-duo-1") | .udid] | .[0] // empty')
[[ -n $duo && $duo != "$DUO_BASE" ]] || fail "no pool-test-duo-1 listed in the default set: $OUT"
[[ $(jq -r .runtime "$DEFAULT_SET/$duo/device.plist") == "$DUO_RUNTIME" ]] || fail "the member has the wrong runtime"
[[ $(jq -r .deviceType "$DEFAULT_SET/$duo/device.plist") == "$DUO_TYPE" ]] || fail "the member has the wrong device type"
grep -qx 'data of iPhone Duo' "$DEFAULT_SET/$duo/data/marker" || fail "pool-test-duo-1 does not hold the base's data"
grep -q "^Devices: simctl create pool-test-duo-1 $DUO_TYPE $DUO_RUNTIME\$" "$XCRUN_TRACE" ||
  fail "the member was not created in the default set with the base's type and runtime"
! grep -q '^ProtectedDevices: simctl \(clone\|create\|delete\|erase\|boot\|rename\)' "$XCRUN_TRACE" ||
  fail "init --clone-from changed the protected set: $(cat "$XCRUN_TRACE")"
[[ $(cd "$PROTECTED_SET" && find . -type f | LC_ALL=C sort | xargs md5sum) == "$protected_before" ]] ||
  fail "init --clone-from changed files in the protected set"
grep -q "simslim on $duo" "$XCRUN_TRACE" || fail "the member was not slimmed"
# A rerun finds the member and creates nothing.
: >"$XCRUN_TRACE"
"$SIM_LEASE" init --device duo --clone-from "$DUO_BASE" >/dev/null 2>&1 || fail "init --clone-from rerun failed"
! grep -q 'simctl create' "$XCRUN_TRACE" || fail "rerun created another member"
# The base must be in the protected set, and shut down.
xcrun simctl delete "$duo"
run_cmd "$SIM_LEASE" init --device duo --clone-from "$OTHER"
expect_refused "$OTHER is not in the protected set" "clone from outside the protected set"
set_state "$PROTECTED_SET" "$DUO_BASE" Booted
run_cmd "$SIM_LEASE" init --device duo --clone-from "$DUO_BASE"
expect_refused "$DUO_BASE is Booted" "clone of a booted base"
set_state "$PROTECTED_SET" "$DUO_BASE" Shutdown
# no_duo_member: no pool-test-duo-1 is listed in the default set.
no_duo_member() {
  ! xcrun simctl list devices --json | jq -e 'any(.devices[][]; .name == "pool-test-duo-1")' >/dev/null
}
# The member's data lost a file in the copy: delete the member, stop.
run_cmd env FAKE_LOSE_MARKERS=1 "$SIM_LEASE" init --device duo --clone-from "$DUO_BASE"
expect_refused "same files" "a clone whose data copy lost a file"
no_duo_member || fail "a clone whose data copy lost a file was kept"
grep -qx 'data of iPhone Duo' "$PROTECTED_SET/$DUO_BASE/data/marker" || fail "the base lost its data"
# The member does not list as expected: delete it, stop.
run_cmd env FAKE_WRONG_DEFAULT=pool-test-duo-1 "$SIM_LEASE" init --device duo --clone-from "$DUO_BASE"
expect_refused "does not list as" "a clone that does not list as expected"
no_duo_member || fail "a clone that does not list as expected was kept"
# simctl create printed a protected UDID: touch nothing.
run_cmd env FAKE_CREATE_PRINTS="$GBO" "$SIM_LEASE" init --device duo --clone-from "$DUO_BASE"
expect_refused "a protected UDID" "a create that printed a protected UDID"
listed "$PROTECTED_SET" "$GBO" || fail "a create that printed a protected UDID changed $GBO"
# A base whose device type or runtime is not the pool's: refuse before
# creating anything, so no wrong member is left behind for the next init.
run_cmd env SIM_LEASE_PREFIX=pool-mismatch- "$SIM_LEASE" init --pool-size 1 --clone-from "$DUO_BASE"
expect_refused "device type" "a clone of a Duo base into the iPhone pool"
! xcrun simctl list devices --json | jq -e 'any(.devices[][]; .name == "pool-mismatch-iphone-1")' >/dev/null ||
  fail "a refused clone left a member behind"
SPARE2=66666666-6666-4666-8666-666666666666
add_device "$PROTECTED_SET" "$SPARE2" "spare with another runtime" "$IPHONE_TYPE" "$DUO_RUNTIME"
fake_restart
run_cmd env SIM_LEASE_PREFIX=pool-mismatch- "$SIM_LEASE" init --pool-size 1 --clone-from "$SPARE2"
expect_refused "runtime" "a clone of a base with another runtime"
! xcrun simctl list devices --json | jq -e 'any(.devices[][]; .name == "pool-mismatch-iphone-1")' >/dev/null ||
  fail "a refused clone left a member behind"
rm -rf "${PROTECTED_SET:?}/$SPARE2"
fake_restart
# The base's data cannot be cloned and a full copy would not fit: refuse
# before creating the member. (Where cloning works natively, as on a Mac,
# FAKE_REFLINK has no effect and this is skipped.)
if [[ $(uname) != Darwin ]]; then
  truncate -s 8T "$PROTECTED_SET/$DUO_BASE/data/huge"
  run_cmd timeout 300 env FAKE_REFLINK=0 "$SIM_LEASE" init --device duo --clone-from "$DUO_BASE"
  expect_refused "not enough free space" "a clone whose data copy does not fit"
  no_duo_member || fail "a clone whose data copy does not fit created a member"
  rm -f "$PROTECTED_SET/$DUO_BASE/data/huge"
fi
# If simctl create printed the base's own UDID, filling "the new member" would
# overwrite a device of that UDID in the default set. Here an unprotected base
# is in both sets, so only the same-UDID check can stop it.
SPARE=55555555-5555-4555-8555-555555555555
add_device "$PROTECTED_SET" "$SPARE" "spare base" "$IPHONE_TYPE" "$IPHONE_RUNTIME"
add_device "$DEFAULT_SET" "$SPARE" "spare in default" "$IPHONE_TYPE" "$IPHONE_RUNTIME"
fake_restart
run_cmd env SIM_LEASE_PREFIX=pool-clone- FAKE_CREATE_PRINTS="$SPARE" "$SIM_LEASE" init --pool-size 1 --clone-from "$SPARE"
expect_refused "base's UDID $SPARE" "a create that printed the base's UDID"
grep -qx 'data of spare in default' "$DEFAULT_SET/$SPARE/data/marker" ||
  fail "the default-set $SPARE was overwritten with the base's data"
grep -qx 'data of spare base' "$PROTECTED_SET/$SPARE/data/marker" || fail "the base $SPARE changed"
rm -rf "${PROTECTED_SET:?}/$SPARE" "${DEFAULT_SET:?}/$SPARE"
fake_restart
# Without --clone-from, init still creates a missing member, with no base data.
: >"$XCRUN_TRACE"
"$SIM_LEASE" init --device duo >/dev/null 2>&1 || fail "init --device duo failed"
grep -q '^Devices: simctl create pool-test-duo-1 ' "$XCRUN_TRACE" || fail "plain init did not create"
duo=$(xcrun simctl list devices --json | jq -r '[.devices[][] | select(.name == "pool-test-duo-1") | .udid] | .[0] // empty')
[[ -n $duo && ! -e $DEFAULT_SET/$duo/data/marker ]] || fail "plain init copied base data"

# 10. Undo. Refused while one is booted; the dry run changes nothing.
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
# A pending record left empty by a first run that stopped early: say so, and
# start over.
: >"$BACKUPS/protect-undo.pending"
# First run: copy into a staging set, verify, back up, and place each folder
# in the default set. The open default set does not list a placed folder until
# the service restarts, so undo stops there and says so. The protected copies
# stay in place and listed.
run_cmd "$SIM_LEASE" protect-undo
expect_ok "restart CoreSimulatorService" "undo first run"
grep -q "nothing was pending" <<<"$OUT" || fail "an empty pending record was not reported: $OUT"
for udid in "$GBO" "$DUO_BASE"; do
  listed "$PROTECTED_SET" "$udid" || fail "$udid left the protected set before the restart"
  [[ -f $DEFAULT_SET/$udid/data/marker ]] || fail "$udid was not placed in the default set"
  grep -q "^sim-lease: backup of $udid: $BACKUPS/" <<<"$OUT" || fail "no undo backup for $udid: $OUT"
done
! staging_left || fail "undo left a staging set behind"
# Before the restart, a rerun finishes nothing and changes nothing.
before=$(snapshot)
run_cmd "$SIM_LEASE" protect-undo
expect_refused "restart CoreSimulatorService" "undo rerun before the restart"
[[ $(snapshot) == "$before" ]] || fail "an undo rerun before the restart changed files"
listed "$PROTECTED_SET" "$GBO" || fail "an undo rerun before the restart removed a protected copy"
# Without its pending record, a placed folder that the default set does not
# list is not ours to overwrite: refuse.
mv "$BACKUPS/protect-undo.pending" "$TMP/pending"
run_cmd "$SIM_LEASE" protect-undo
expect_refused "that it does not list" "an undo onto an unlisted folder"
mv "$TMP/pending" "$BACKUPS/protect-undo.pending"
# After the restart the default set lists them: the rerun deletes the
# protected copies through simctl, but only for protected UDIDs listed
# unchanged, and only while the protected copies are shut down.
fake_restart
cp "$BACKUPS/protect-undo.pending" "$TMP/pending"
printf '%s|%s\n' "$OTHER" "My own iPhone|$IPHONE_RUNTIME|$IPHONE_TYPE|Shutdown" >>"$BACKUPS/protect-undo.pending"
run_cmd "$SIM_LEASE" protect-undo
expect_refused "not a protected" "an undo pending record naming an unprotected sim"
cp "$TMP/pending" "$BACKUPS/protect-undo.pending"
jq '.name = "renamed"' "$DEFAULT_SET/$GBO/device.plist" >"$TMP/meta" && cp "$DEFAULT_SET/$GBO/device.plist" "$TMP/meta.orig" &&
  mv "$TMP/meta" "$DEFAULT_SET/$GBO/device.plist"
run_cmd "$SIM_LEASE" protect-undo
expect_refused "lists $GBO as" "an undo whose placed folder lists differently"
mv "$TMP/meta.orig" "$DEFAULT_SET/$GBO/device.plist"
by_hand --set "$PROTECTED_SET" boot "$GBO"
run_cmd "$SIM_LEASE" protect-undo
expect_refused "in use in the protected set" "an undo while a protected copy is booted"
by_hand --set "$PROTECTED_SET" shutdown "$GBO"
{ listed "$PROTECTED_SET" "$GBO" && listed "$PROTECTED_SET" "$DUO_BASE"; } || fail "a refused undo deleted a protected copy"
run_cmd "$SIM_LEASE" protect-undo
[[ $RC -eq 0 ]] || fail "protect-undo after the restart failed: $OUT"
for udid in "$GBO" "$DUO_BASE"; do
  [[ ! -e $PROTECTED_SET/$udid ]] || fail "$udid is still in the protected set"
  ! listed "$PROTECTED_SET" "$udid" || fail "the protected set still lists $udid"
  default_listed "$udid" || fail "$udid is not back in the default set"
  [[ -f $DEFAULT_SET/$udid/data/marker ]] || fail "$udid data did not come back"
done
run_cmd "$SIM_LEASE" protect-undo
expect_ok "$GBO is already in the default set" "undo rerun"
# Back in the default set, they are covered by the keyword rule again.
by_hand erase all
[[ $RC -eq 77 ]] || fail "'erase all' after protect-undo not refused ($RC): $OUT"
[[ ! -e $FAKE/violations ]] || fail "protected sim touched in the default set: $(cat "$FAKE/violations")"
[[ $(wc -l <"$FAKE/protected-deletes") -eq 2 ]] || fail "a protected sim was deleted from the default set after the move"

# 11. Moving them again right after an undo: the service still has the
#     protected set's path open (empty), so it would not list the renamed
#     staging set there. The move notices, takes the copies away again, keeps
#     the originals and asks for a restart; after one it succeeds.
run_cmd "$SIM_LEASE" protect-migrate
expect_refused "Restart it" "a move into a path the service has open"
for udid in "$GBO" "$DUO_BASE"; do
  default_listed "$udid" || fail "a refused move left $udid unlisted in the default set"
  [[ -f $DEFAULT_SET/$udid/data/marker ]] || fail "a refused move removed the original $udid"
done
[[ ! -e $PROTECTED_SET ]] || fail "a refused move left the protected set behind"
! staging_left || fail "a refused move left a staging set behind"
[[ $(wc -l <"$FAKE/protected-deletes") -eq 2 ]] || fail "a refused move deleted an original"
fake_restart
mkdir -p "$PROTECTED_SET"
: >"$PROTECTED_SET/.DS_Store"
run_cmd "$SIM_LEASE" protect-migrate
[[ $RC -eq 0 ]] || fail "the move after a restart failed: $OUT"
for udid in "$GBO" "$DUO_BASE"; do
  listed "$PROTECTED_SET" "$udid" || fail "$udid not in the protected set after the second move"
  ! default_listed "$udid" || fail "$udid still in the default set after the second move"
done

echo 'protected-set test: PASS'
