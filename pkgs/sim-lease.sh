# shellcheck shell=bash

PREFIX=${SIM_LEASE_PREFIX:-pool-}
IPHONE_POOL_SIZE=${SIM_LEASE_POOL_SIZE:-2}
DUO_POOL_SIZE=${SIM_LEASE_DUO_POOL_SIZE:-1}
POOL_SIZE_FLAG=
POOL_SIZE=
# Device kinds sharing one prefix, queue, state directory, and boot cap.
# iphone: the base iPhone pool (default). duo: the iPhone Duo pool, which needs
# Apple's device-specific runtime (for example iOS-27-2-iPhone19-4).
DEVICE=iphone
MEMBER_STEM=iphone
DEVICE_TYPE_FLAG=
DUO_DEVICE_TYPE=com.apple.CoreSimulator.SimDeviceType.iPhone-Duo
MAX_BOOTED=${SIM_LEASE_MAX_BOOTED:-2}
STATE_DIR=${SIM_LEASE_STATE_DIR:-/tmp/sim-lease}
POLL_INTERVAL=${SIM_LEASE_POLL_INTERVAL:-2}
DEVICE_TYPE_REQUEST=${SIM_LEASE_DEVICE_TYPE:-}
RUNTIME_REQUEST=${SIM_LEASE_RUNTIME:-}
DEVICE_TYPE=
RUNTIME=
CURRENT_UDID=
CURRENT_NAME=
CURRENT_STARTED=
CURRENT_TOKEN=
# The xcrun/simctl/xcodebuild guard shims, put first on PATH for a lease's command. Set by
# the packaging; without it the command runs with the caller's PATH.
GUARD_DIR=${GUARD_DIR:-}
CAPACITY_ANNOUNCED=0
CAPACITY_WAITING=0
CURRENT_CLEANUP=slim
UNDO_STOCK=0
# protect-migrate and protect-undo: print the plan only.
DRY_RUN=0
# init: build a missing pool member by cloning this UDID of the protected set.
CLONE_FROM=
# protect-migrate and protect-undo keep a tarball of each device they move here.
BACKUP_DIR=${SIM_LEASE_BACKUP_DIR:-$HOME/Library/Developer/CoreSimulator/sim-lease-backups}

# Known non-pool devices (PROTECTED_UDIDS, is_protected_udid) come from
# sim-lease-protected.sh, which the packaging puts in front of this file.

usage() {
  cat <<'EOF'
Usage:
  sim-lease init [--device iphone|duo] [--device-type TYPE] [--runtime RUNTIME] [--pool-size N] [--max-booted N] [--clone-from UDID]
  sim-lease run [--device iphone|duo] [--device-type TYPE] [--runtime RUNTIME] -- COMMAND [ARG ...]
  sim-lease status [--device iphone|duo] [--device-type TYPE] [--runtime RUNTIME]
  sim-lease undo [--device iphone|duo] [--stock] POOL_UDID
  sim-lease protect-migrate [--dry-run]
  sim-lease protect-undo [--dry-run]
  sim-lease --help

Commands:
  init     Create missing fixed pool sims, run simslim on each, then shut them down.
           With --clone-from UDID, fill each missing one with the data of UDID,
           a simulator of the protected device set.
  run      Queue for a boot slot, lease a pool sim, and run COMMAND with SIM_UDID.
  status   Show pool devices, lease liveness, booted devices, and orphans.
  undo     Reset one unprotected pool UDID for reuse: reclaim a stale lease, apply
           and verify simslim, clean it, and shut it down. With --stock, restore
           it to stock instead (teardown): run refuses it until init.
  protect-migrate
           Move the protected sims out of the default device set into the
           protected set (SIM_LEASE_PROTECTED_SET): copy and verify in a staging
           set, back up, rename it to the protected set, then delete the
           originals. Refuses while one is not shut down; safe to rerun.
  protect-undo
           Move them back into the default device set. Takes two runs, with a
           CoreSimulatorService restart (reboot, or log out and in) between.

--device selects the pool: iphone (default, ${SIM_LEASE_PREFIX:-pool-}iphone-1..N)
or duo (iPhone Duo, ${SIM_LEASE_PREFIX:-pool-}duo-1..N, one sim by default).
--device-type cannot be combined with --device duo. The boot cap is shared by
all device kinds. run never creates, erases, or deletes a simulator. Cleanup uninstalls user apps, resets the
keychain, verifies simslim state, and shuts down only the leased pool sim.
EOF
}

log() {
  printf 'sim-lease: %s\n' "$*" >&2
}

die() {
  log "error: $*"
  exit 1
}

assert_unprotected_udid() {
  local udid=$1
  if is_protected_udid "$udid"; then
    die "$udid is protected (known non-pool); refusing every simulator operation"
  fi
}

select_device() {
  case $DEVICE in
    iphone)
      MEMBER_STEM=iphone
      POOL_SIZE=${POOL_SIZE_FLAG:-$IPHONE_POOL_SIZE}
      IPHONE_POOL_SIZE=$POOL_SIZE
      ;;
    duo)
      [[ -z $DEVICE_TYPE_FLAG ]] || die "--device-type cannot be combined with --device duo"
      MEMBER_STEM=duo
      POOL_SIZE=${POOL_SIZE_FLAG:-$DUO_POOL_SIZE}
      DUO_POOL_SIZE=$POOL_SIZE
      DEVICE_TYPE_REQUEST=$DUO_DEVICE_TYPE
      ;;
    *)
      die "unknown device: $DEVICE (expected iphone or duo)"
      ;;
  esac
}

validate_settings() {
  [[ $PREFIX =~ ^pool-[A-Za-z0-9._-]*$ ]] || die "SIM_LEASE_PREFIX must match pool-[A-Za-z0-9._-]*"
  [[ $IPHONE_POOL_SIZE =~ ^[1-9][0-9]*$ ]] || die "pool size must be a positive integer"
  [[ $DUO_POOL_SIZE =~ ^[1-9][0-9]*$ ]] || die "Duo pool size must be a positive integer"
  [[ $MAX_BOOTED =~ ^[1-9][0-9]*$ ]] || die "max booted must be a positive integer"
  [[ $POLL_INTERVAL =~ ^[0-9]+([.][0-9]+)?$ ]] || die "poll interval must be numeric"
  POOL_STATE=$STATE_DIR/$PREFIX
  LEASE_DIR=$POOL_STATE/leases
  LOCK_DIR=$POOL_STATE/locks
  QUEUE_LOCK=$STATE_DIR/queue.lock
}

ensure_state() {
  mkdir -p "$LEASE_DIR" "$LOCK_DIR"
  : >>"$QUEUE_LOCK"
}

all_devices_json() {
  xcrun simctl list devices --json
}

booted_devices_json() {
  xcrun simctl list devices booted --json
}

# protected_set_json: the protected set's devices, as `simctl list devices
# --json` gives them; none while the set does not exist (simctl would create
# it). Pool lookups and orphan cleanup never look here: only the boot cap and
# status do, because a protected sim a person booted still uses the host.
protected_set_json() {
  if [[ -d $PROTECTED_SET ]]; then
    xcrun simctl --set "$PROTECTED_SET" list devices --json
  else
    printf '{"devices": {}}\n'
  fi
}

# host_active_count DEFAULT_JSON: active sims of the default set (from its
# listing) plus those of the protected set.
host_active_count() {
  local default protected json
  default=$(active_count "$1")
  json=$(protected_set_json) || return 1
  protected=$(active_count "$json")
  printf '%s\n' "$((default + protected))"
}

# Moving devices between device sets. CoreSimulatorService scans a set once,
# when it first opens it; after that it knows only the devices it creates,
# clones or deletes there itself. A device folder copied into a set it already
# has open (the default set always is) is not listed until the service
# restarts, which would stop every running simulator. So:
#
# - a copy is verified in a fresh staging set, which the service has never
#   opened and therefore scans;
# - protect-migrate renames the verified staging set to the protected set,
#   which must be new to the service, and deletes the originals from the
#   default set through simctl;
# - init --clone-from creates the pool member in the default set through
#   simctl and fills its data folder from the base;
# - protect-undo places the verified folders in the default set and finishes,
#   deleting the protected copies through simctl, once a restart has made the
#   default set list them.
#
# Originals are never removed until their copies are listed where they belong.

# is_default_set SET: SET is the default device set.
is_default_set() {
  [[ $(normalize_path "$1") == "$(normalize_path "$DEFAULT_SET")" ]]
}

# uses_real_default_set SET: SET is the default set and SIM_LEASE_DEFAULT_SET
# does not point it elsewhere (as a rehearsal or a test does).
uses_real_default_set() {
  [[ -z ${SIM_LEASE_DEFAULT_SET:-} ]] && is_default_set "$1"
}

# simctl_in SET ARG...: `xcrun simctl ARG...` on device set SET. The real
# default set is addressed without --set, as every other tool addresses it.
simctl_in() {
  local set=$1
  shift
  if uses_real_default_set "$set"; then
    xcrun simctl "$@"
  else
    xcrun simctl --set "$set" "$@"
  fi
}

# real_xcrun: the first xcrun on PATH that is not the sim-lease guard. Only for
# sim-lease's own deletes of a protected UDID after a verified move, which the
# guard refuses to everyone else.
real_xcrun() {
  local dir candidate magic line2
  local -a dirs
  IFS=: read -r -a dirs <<<"$PATH"
  for dir in "${dirs[@]}"; do
    candidate=${dir:-.}/xcrun
    [[ -f $candidate && -x $candidate ]] || continue
    magic='' line2=''
    IFS= read -r -n 2 magic <"$candidate" 2>/dev/null || true
    if [[ $magic == '#!' ]]; then
      { IFS= read -r _ && IFS= read -r line2; } <"$candidate" 2>/dev/null || true
      [[ $line2 == '# sim-lease-guard: shim for xcrun and simctl' ]] && continue
    fi
    printf '%s\n' "$candidate"
    return 0
  done
  return 1
}

# delete_in_set SET UDID: delete device UDID from SET through simctl, so the
# service forgets it at once, past the guard.
delete_in_set() {
  local set=$1 udid=$2 xcrun_path
  xcrun_path=$(real_xcrun) || die "no xcrun on PATH besides the sim-lease guard"
  if uses_real_default_set "$set"; then
    "$xcrun_path" simctl delete "$udid"
  else
    "$xcrun_path" simctl --set "$set" delete "$udid"
  fi
}

# set_device_field SET UDID FIELD: FIELD (name, state, runtime or deviceType)
# of device UDID (any case) as SET lists it, or nothing when SET does not.
set_device_field() {
  local set=$1 udid=$2 field=$3 json
  json=$(simctl_in "$set" list devices --json) || die "cannot list the device set $set"
  jq -r --arg u "$udid" --arg f "$field" '
    [.devices | to_entries[] | .key as $runtime | .value[] |
      select((.udid | ascii_upcase) == ($u | ascii_upcase)) |
      {name, state, runtime: $runtime, deviceType: .deviceTypeIdentifier}[$f]][0] // empty' <<<"$json"
}

# set_device_dir SET UDID: the directory of device UDID (any case) in SET.
set_device_dir() {
  local set=$1 udid=$2 dir
  for dir in "$set"/*/; do
    dir=${dir%/}
    if [[ ${dir##*/} == "${udid^^}" || ${dir##*/} == "${udid,,}" ]]; then
      printf '%s\n' "$dir"
      return 0
    fi
  done
  return 1
}

# set_lists SET UDID: SET exists and lists UDID. A missing set is not opened:
# simctl would create it.
set_lists() {
  [[ -d $1 ]] || return 1
  [[ -n $(set_device_field "$1" "$2" name) ]]
}

# Copies and backups. On one volume a copy can share the original's blocks
# (APFS clonefile on macOS, a reflink elsewhere) and take next to no space:
# simulator folders run to gigabytes. Apple's cp -c and ditto --clone fall back
# to a full copy without saying so, so on macOS cloning is decided up front:
# source and target must be on the same APFS volume. A full copy is made only
# after plan_copies has found room for it, with SPACE_HEADROOM_KIB to spare.
SPACE_HEADROOM_KIB=1048576

# existing_dir DIR: DIR, or its nearest ancestor that exists.
existing_dir() {
  local dir=$1
  while [[ ! -d $dir && $dir == /*/* ]]; do
    dir=${dir%/*}
  done
  printf '%s\n' "$dir"
}

# volume_of DIR: the mount point of the filesystem that holds DIR.
volume_of() {
  local line mount_point
  line=$(df -P "$(existing_dir "$1")" | tail -n 1)
  read -r _ _ _ _ _ mount_point <<<"$line"
  printf '%s\n' "$mount_point"
}

# free_kib DIR: the free KiB on the filesystem that holds DIR.
free_kib() {
  local line avail
  line=$(df -Pk "$(existing_dir "$1")" | tail -n 1)
  read -r _ _ _ avail _ <<<"$line"
  printf '%s\n' "$avail"
}

# used_kib PATH: the KiB that PATH takes on disk.
used_kib() {
  local out
  out=$(du -sk "$1") || return 1
  printf '%s\n' "${out%%[[:space:]]*}"
}

# size_kib PATH: the apparent size of PATH in KiB, what a full copy may need.
size_kib() {
  local out
  out=$(du -sk --apparent-size "$1" 2>/dev/null) || out=$(du -A -s -k "$1") || return 1
  printf '%s\n' "${out%%[[:space:]]*}"
}

# gib KIB: KIB in GiB, with one decimal.
gib() {
  printf '%d.%d' $(($1 / 1048576)) $(($1 % 1048576 * 10 / 1048576))
}

# can_clone SRC DSTDIR: a copy of SRC into DSTDIR can share SRC's blocks.
can_clone() {
  local src=$1 dst file probe src_dev dst_dev
  dst=$(existing_dir "$2")
  if [[ ${OSTYPE:-} == darwin* ]]; then
    src_dev=$(/usr/bin/stat -f %d "$src" 2>/dev/null) || return 1
    dst_dev=$(/usr/bin/stat -f %d "$dst" 2>/dev/null) || return 1
    [[ -n $src_dev && $src_dev == "$dst_dev" ]] || return 1
    /sbin/mount | grep -qF " on $(volume_of "$dst") (apfs,"
    return
  fi
  # Elsewhere, try a reflink of one small file (a reflink of a large one can
  # take a while).
  file=$(find "$src" -type f -size -64k -print -quit 2>/dev/null)
  [[ -n $file ]] || return 0
  probe=$(mktemp "$dst/.sim-lease-probe.XXXXXX") || return 1
  rm -f "$probe"
  if cp --reflink=always "$file" "$probe" 2>/dev/null; then
    rm -f "$probe"
    return 0
  fi
  rm -f "$probe"
  return 1
}

# plan_copies SRC DSTDIR [SRC DSTDIR ...]: check that copies of each SRC into
# its DSTDIR fit: clones take no space, full copies their size, summed per
# volume, with SPACE_HEADROOM_KIB left over. With DRY_RUN, say which each
# would be. Fails, saying why, if they do not fit.
plan_copies() {
  local src dst volume need free fits=0
  local -A needs=() dirs=()
  while (($# >= 2)); do
    src=$1 dst=$2
    shift 2
    if can_clone "$src" "$dst"; then
      ((DRY_RUN)) && log "would clone $src into $dst (no extra space)"
      continue
    fi
    need=$(size_kib "$src") || die "cannot measure the size of $src"
    volume=$(volume_of "$dst")
    needs[$volume]=$((${needs[$volume]:-0} + need))
    dirs[$volume]=$dst
    ((DRY_RUN)) && log "would copy $src in full into $dst ($(gib "$need") GiB)"
  done
  for volume in "${!needs[@]}"; do
    free=$(free_kib "${dirs[$volume]}")
    if ((free < needs[$volume] + SPACE_HEADROOM_KIB)); then
      log "not enough free space on $volume: the full copies need $(gib "${needs[$volume]}") GiB, plus 1 GiB to spare, and it has $(gib "$free") GiB free"
      fits=1
    fi
  done
  return "$fits"
}

# copy_device_folder SRC DST: DST becomes a copy of folder SRC with its
# extended attributes, ACLs and file flags (GNU cp -pR would drop them on
# macOS): a clone where possible, else a full copy (ditto on macOS).
copy_device_folder() {
  local src=$1 dst=$2 before after used
  if can_clone "$src" "${dst%/*}"; then
    log "cloning $src (no extra space)"
    before=$(free_kib "${dst%/*}")
    if [[ ${OSTYPE:-} == darwin* ]]; then
      /bin/cp -c -R -p "$src" "$dst" || return
    else
      cp -a --reflink=always "$src" "$dst" || return
    fi
    # cp -c falls back to a full copy without saying so: a clone that took
    # about the folder's size in free space was not one. (Small folders are
    # left out: other writers make the difference noise.)
    after=$(free_kib "${dst%/*}")
    used=$(used_kib "$src")
    if ((used >= 65536 && before - after > used / 2)); then
      rm -rf "${dst:?}"
      log "error: the copy of $src took $(gib $((before - after))) GiB of free space, so it was not a clone (the filesystem copied it in full); removed it"
      return 1
    fi
    return 0
  fi
  log "copying $src in full"
  if [[ ${OSTYPE:-} == darwin* ]]; then
    /usr/bin/ditto "$src" "$dst"
  else
    cp -a "$src" "$dst"
  fi
}

# tree_listing DIR: every path under DIR, relative and sorted.
tree_listing() {
  (cd "$1" && find . | LC_ALL=C sort)
}

# device_signature SET UDID: name|runtime|deviceType|state as SET lists it.
# Fails if SET does not list UDID or a field is empty.
device_signature() {
  local field out=() value
  for field in name runtime deviceType state; do
    value=$(set_device_field "$1" "$2" "$field")
    [[ -n $value ]] || return 1
    out+=("$value")
  done
  local IFS='|'
  printf '%s\n' "${out[*]}"
}

# backup_device DIR: a backup of device folder DIR in BACKUP_DIR, printed: a
# clone of the folder where possible (no extra space), else a tarball. Fails,
# leaving nothing behind, if it cannot write one.
backup_device() {
  local dir=$1 base
  mkdir -p "$BACKUP_DIR" 2>/dev/null || return 1
  base=$BACKUP_DIR/${dir##*/}-$(date -u +%Y%m%dT%H%M%SZ)-$$
  if can_clone "$dir" "$BACKUP_DIR"; then
    if ! copy_device_folder "$dir" "$base" ||
      [[ $(tree_listing "$dir") != "$(tree_listing "$base")" ]]; then
      rm -rf "${base:?}"
      return 1
    fi
    printf '%s\n' "$base"
    return 0
  fi
  if ! tar -czf "$base.tar.gz" -C "${dir%/*}" "${dir##*/}"; then
    rm -f "$base.tar.gz"
    return 1
  fi
  printf '%s\n' "$base.tar.gz"
}

# clone_from_protected UDID NAME: build NAME in the default device set from
# UDID, a shut-down simulator of the protected set, and print the new UDID.
# simctl clone works only within one set, and a folder copied into the default
# set would not be listed, so the member is created there through simctl (with
# the base's device type and runtime) and its data folder is replaced by a
# copy of the base's. The protected set is only read.
clone_from_protected() {
  local source=$1 name=$2 base state runtime type udid dir expected
  # init finds and slims pool members in the real default set.
  [[ -z ${SIM_LEASE_DEFAULT_SET:-} ]] ||
    die "init --clone-from works on the real default set; unset SIM_LEASE_DEFAULT_SET"
  if ! base=$(set_device_dir "$PROTECTED_SET" "$source") || ! set_lists "$PROTECTED_SET" "$source"; then
    die "$source is not in the protected set ($PROTECTED_SET); move it there with 'sim-lease protect-migrate', or check the UDID"
  fi
  state=$(set_device_field "$PROTECTED_SET" "$source" state)
  [[ $state == Shutdown ]] || die "$source is $state in the protected set; it can be cloned only while shut down"
  runtime=$(set_device_field "$PROTECTED_SET" "$source" runtime)
  type=$(set_device_field "$PROTECTED_SET" "$source" deviceType)
  [[ -n $runtime && -n $type ]] || die "the protected set lists $source without a runtime or device type"
  # A member of another type or runtime would be left behind, and every later
  # init for this prefix would refuse it.
  [[ $type == "$DEVICE_TYPE" ]] ||
    die "$source has device type $type, but this pool uses $DEVICE_TYPE; choose the matching --device or prefix. Nothing was created"
  [[ $runtime == "$RUNTIME" ]] ||
    die "$source has runtime $runtime, but this pool uses $RUNTIME; pass --runtime $runtime. Nothing was created"
  if [[ -d $base/data ]]; then
    plan_copies "$base/data" "$DEFAULT_SET" || die "stopping before creating $name; nothing was changed"
  fi
  udid=$(xcrun simctl create "$name" "$type" "$runtime") || die "cannot create $name ($type, $runtime)"
  udid=${udid//[[:space:]]/}
  [[ $udid =~ ^[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}$ ]] || die "simctl create printed '$udid', not a UDID"
  # Everything below writes into the new member; it must be a new device.
  [[ ${udid^^} != "${source^^}" ]] || die "simctl create printed the base's UDID $source; touching nothing"
  ! is_protected_udid "$udid" || die "simctl create printed $udid, a protected UDID; touching nothing"
  dir=$(set_device_dir "$DEFAULT_SET" "$udid") || die "the new member $udid has no folder in $DEFAULT_SET"
  if [[ -d $base/data ]]; then
    rm -rf "${dir:?}/.data.partial" "${dir:?}/.data.old"
    if ! copy_device_folder "$base/data" "$dir/.data.partial"; then
      rm -rf "${dir:?}/.data.partial"
      xcrun simctl delete "$udid" || log "warning: cannot delete the unfinished member $udid"
      die "cannot copy the data of $source into $name; deleted the unfinished member"
    fi
  fi
  expected="$name|$runtime|$type|Shutdown"
  if [[ $(device_signature "$DEFAULT_SET" "$udid" || true) != "$expected" ]]; then
    rm -rf "${dir:?}/.data.partial"
    xcrun simctl delete "$udid" || log "warning: cannot delete the unfinished member $udid"
    die "the new member $udid does not list as '$expected'; deleted it"
  fi
  if [[ -d $base/data ]]; then
    if [[ $(tree_listing "$base/data") != "$(tree_listing "$dir/.data.partial")" ]]; then
      rm -rf "${dir:?}/.data.partial"
      xcrun simctl delete "$udid" || log "warning: cannot delete the unfinished member $udid"
      die "the copy of the data of $source does not hold the same files; deleted the unfinished member $name"
    fi
    if [[ -e $dir/data ]]; then
      mv -T "$dir/data" "$dir/.data.old"
    fi
    mv -T "$dir/.data.partial" "$dir/data"
    rm -rf "${dir:?}/.data.old"
  fi
  log "built $name ($udid) from $source in the protected set"
  printf '%s\n' "$udid"
}

# A staging set being filled by this run; removed if the run stops.
PROTECT_STAGING=

# remove_stale_staging: staging sets left by an interrupted run (the queue
# lock is held, so no other run owns one).
remove_stale_staging() {
  local dir
  for dir in "${PROTECTED_SET%/*}"/.sim-lease-staging.* "${DEFAULT_SET%/*}"/.sim-lease-staging.*; do
    [[ -d $dir ]] || continue
    log "removing the staging set $dir left by an interrupted run"
    rm -rf "$dir"
  done
}

# undo_pending_file: written when protect-undo has placed the folders in the
# default set and waits for a CoreSimulatorService restart. Kept with the
# backups: /tmp does not survive a reboot.
undo_pending_file() {
  printf '%s/protect-undo.pending\n' "$BACKUP_DIR"
}

# finish_undo: after a restart, the default set lists the placed folders;
# delete the protected copies through simctl.
finish_undo() {
  local pending line udid expected actual
  local -a entries=()
  pending=$(undo_pending_file)
  mapfile -t entries <"$pending"
  for line in "${entries[@]}"; do
    udid=${line%%|*} expected=${line#*|}
    is_protected_udid "$udid" ||
      die "$pending names $udid, which is not a protected UDID; check that file by hand. Nothing was changed"
    actual=$(device_signature "$DEFAULT_SET" "$udid" || true)
    if [[ -z $actual ]]; then
      die "$udid is placed in the default set but not listed there yet: restart CoreSimulatorService while no simulator runs (reboot, or log out and in), then run 'sim-lease protect-undo' again. Nothing was changed"
    fi
    [[ $actual == "$expected" ]] ||
      die "the default set lists $udid as '$actual', not '$expected'; check it by hand (backups: $BACKUP_DIR). Nothing was changed"
    if set_lists "$PROTECTED_SET" "$udid"; then
      [[ $(set_device_field "$PROTECTED_SET" "$udid" state) == Shutdown ]] ||
        die "$udid is in use in the protected set; shut it down, then rerun. Nothing was changed"
    fi
  done
  for line in "${entries[@]}"; do
    udid=${line%%|*}
    if set_lists "$PROTECTED_SET" "$udid"; then
      delete_in_set "$PROTECTED_SET" "$udid" ||
        die "cannot delete $udid from the protected set; it is also in the default set now"
    fi
    log "moved $udid to the default set ($DEFAULT_SET)"
  done
  rm -f "$pending"
}

# cmd_protect migrate|undo: move the protected sims from the default device
# set into the protected set (migrate), or back (undo). Each one is checked
# first (none may be in use or in both sets), copied into a staging set and
# verified there, backed up, and checked again; see the notes above for the
# rest. A sim already in the target set is left as it is, so a rerun confirms
# a finished move.
cmd_protect() {
  local direction=$1 from to from_name to_name udid dir state backup actual staging
  local -a moves=()
  local -A expected=()
  if [[ $direction == migrate ]]; then
    from=$DEFAULT_SET to=$PROTECTED_SET from_name='the default set' to_name='the protected set'
  else
    from=$PROTECTED_SET to=$DEFAULT_SET from_name='the protected set' to_name='the default set'
  fi
  [[ $(normalize_path "$from") != "$(normalize_path "$to")" ]] ||
    die "the protected set and the default set are the same directory ($to)"
  validate_settings
  ensure_state
  # No init or run lists the sets while they change.
  exec 9<>"$QUEUE_LOCK"
  flock -x 9

  if [[ $direction == undo && -f $(undo_pending_file) && ! -s $(undo_pending_file) ]]; then
    # A first run that stopped before placing anything.
    log "nothing was pending from an earlier protect-undo (its record is empty); starting over"
    rm -f "$(undo_pending_file)"
  fi
  if [[ $direction == undo && -f $(undo_pending_file) ]]; then
    ((DRY_RUN)) && {
      log "would finish the undo started earlier: delete the protected copies once the default set lists the placed folders"
      return 0
    }
    finish_undo
    return 0
  fi

  for udid in "${PROTECTED_UDIDS[@]}"; do
    if set_lists "$from" "$udid"; then
      # A set without a folder for it is not opened: the service would then
      # have it open, empty, before the move.
      if set_device_dir "$to" "$udid" >/dev/null && set_lists "$to" "$udid"; then
        die "$udid is in both $from_name and $to_name (an interrupted move?); keep the complete copy, remove the other by hand (backups: $BACKUP_DIR), and rerun"
      fi
      state=$(set_device_field "$from" "$udid" state)
      [[ $state == Shutdown ]] ||
        die "$udid is $state in $from_name; shut it down first, then rerun (nothing was moved)"
      dir=$(set_device_dir "$from" "$udid") || die "$from_name lists $udid, but $from has no folder for it"
      [[ ! -e $to/${dir##*/} ]] || die "$to already has a folder ${dir##*/} that it does not list; remove it by hand and rerun"
      moves+=("$udid")
    elif set_device_dir "$to" "$udid" >/dev/null && set_lists "$to" "$udid"; then
      log "$udid is already in $to_name ($to)"
    else
      log "$udid is in neither set; nothing to move"
    fi
  done

  if ((${#moves[@]} == 0)); then
    log "nothing to move"
    return 0
  fi
  local -a copies=()
  for udid in "${moves[@]}"; do
    dir=$(set_device_dir "$from" "$udid")
    copies+=("$dir" "${to%/*}" "$dir" "$BACKUP_DIR")
  done
  if ((DRY_RUN)); then
    for udid in "${moves[@]}"; do
      dir=$(set_device_dir "$from" "$udid")
      log "would move $udid ($(set_device_field "$from" "$udid" name), $(du -sh "$dir" | cut -f1)) from $from_name ($from) to $to_name ($to): copy and verify in a staging set, back up to $BACKUP_DIR, then place it and remove it from $from_name"
    done
    plan_copies "${copies[@]}" || log "would stop before copying anything: not enough free space"
    return 0
  fi
  plan_copies "${copies[@]}" || die "stopping before copying anything; nothing was changed"
  if [[ $direction == migrate && -e $to ]]; then
    # An empty leftover (an earlier undo) is replaced by the staging set; it
    # may hold only the set's index and Finder's .DS_Store.
    for dir in "$to"/* "$to"/.*; do
      case ${dir##*/} in
        . | .. | device_set.plist | .DS_Store) ;;
        '*' | '.*') [[ -e $dir ]] || continue ;&
        *) die "$to already exists and holds ${dir##*/}; move it away by hand and rerun (nothing was changed)" ;;
      esac
    done
    rm -f "$to/device_set.plist" "$to/.DS_Store"
    rmdir "$to" || die "cannot remove the empty $to"
  fi

  remove_stale_staging
  mkdir -p "${to%/*}"
  staging=$(mktemp -d "${to%/*}/.sim-lease-staging.XXXXXX") || die "cannot create a staging set next to $to"
  PROTECT_STAGING=$staging
  trap '[[ -z $PROTECT_STAGING ]] || rm -rf "$PROTECT_STAGING"' EXIT
  # Copy everything before the service first opens the staging set.
  for udid in "${moves[@]}"; do
    dir=$(set_device_dir "$from" "$udid")
    expected[$udid]=$(device_signature "$from" "$udid") || die "$from_name no longer lists $udid; nothing was changed"
    log "copying $udid to a staging set"
    copy_device_folder "$dir" "$staging/${dir##*/}" ||
      die "cannot copy $dir (disk full?); removed the staging set, the original is untouched"
  done
  for udid in "${moves[@]}"; do
    actual=$(device_signature "$staging" "$udid" || true)
    [[ $actual == "${expected[$udid]}" ]] ||
      die "the copy of $udid in the staging set lists as '${actual:-nothing}', not '${expected[$udid]}'; removed it, the original is untouched"
    dir=$(set_device_dir "$from" "$udid")
    [[ $(tree_listing "$dir") == "$(tree_listing "$staging/${dir##*/}")" ]] ||
      die "the copy of $udid in the staging set does not hold the same files as the original; removed it, the original is untouched"
  done
  for udid in "${moves[@]}"; do
    dir=$(set_device_dir "$from" "$udid")
    backup=$(backup_device "$dir") ||
      die "cannot back up $udid to $BACKUP_DIR; removed its copy, the original is untouched"
    log "backup of $udid: $backup"
  done
  # Someone may have booted one while it was being copied or backed up.
  for udid in "${moves[@]}"; do
    state=$(set_device_field "$from" "$udid" state)
    [[ $state == Shutdown ]] ||
      die "$udid is $state in $from_name now; removed its copy, the original is untouched. Shut it down and rerun"
  done

  if [[ $direction == migrate ]]; then
    mv -T "$staging" "$to" || die "cannot rename the staging set to $to; the originals are untouched"
    PROTECT_STAGING=
    for udid in "${moves[@]}"; do
      actual=$(device_signature "$to" "$udid" || true)
      if [[ $actual != "${expected[$udid]}" ]]; then
        # The service has had this path open before (it cannot be told to
        # look again without a restart): take the copies away again.
        mv -T "$to" "$staging" && PROTECT_STAGING=$staging
        die "$to_name does not list the copy of $udid ('${actual:-nothing}'): CoreSimulatorService has had $to open before. Restart it while no simulator runs (reboot, or log out and in), then rerun; the originals are untouched"
      fi
    done
    for udid in "${moves[@]}"; do
      delete_in_set "$from" "$udid" ||
        die "the copy of $udid is listed in $to_name, but deleting the original failed; check both, then delete the original with '$(real_xcrun) simctl delete $udid'"
      if set_lists "$from" "$udid"; then
        die "$from_name still lists $udid after deleting it; check it by hand"
      fi
      log "moved $udid to $to_name ($to)"
    done
    return 0
  fi

  # undo: place the verified folders in the default set; the service lists them
  # after its next restart, and a rerun then finishes.
  : >"$(undo_pending_file)"
  mkdir -p "$to"
  for udid in "${moves[@]}"; do
    dir=$(set_device_dir "$staging" "$udid")
    mv -T "$dir" "$to/${dir##*/}" || die "cannot place $udid in $to"
    printf '%s|%s\n' "$udid" "${expected[$udid]}" >>"$(undo_pending_file)"
    log "placed $udid in $to_name ($to)"
  done
  log "the copies are in place, but CoreSimulatorService lists a folder added to the default set only after it restarts: restart CoreSimulatorService while no simulator runs (reboot, or log out and in), then run 'sim-lease protect-undo' again to finish. Until then the protected simulators stay in the protected set; leave them shut down"
}

# Flatten simctl's runtime-keyed object and retain the runtime on each record.
flatten_devices() {
  jq -c '.devices | to_entries[] | .key as $runtime | .value[] |
    select(.isAvailable != false) | . + {runtimeIdentifier: $runtime}'
}

resolve_config() {
  local types_json runtimes_json config
  types_json=$(xcrun simctl list devicetypes --json) || die "cannot list simulator device types"
  runtimes_json=$(xcrun simctl list runtimes --json) || die "cannot list simulator runtimes"
  config=$(jq -ner --argjson types "$types_json" --argjson runtimes "$runtimes_json" \
    --arg type_request "$DEVICE_TYPE_REQUEST" --arg runtime_request "$RUNTIME_REQUEST" \
    --arg device "$DEVICE" '
      [$runtimes.runtimes[] as $runtime |
        select($runtime.isAvailable == true and $runtime.platform == "iOS") |
        select($runtime_request == "" or $runtime.name == $runtime_request or
          $runtime.version == $runtime_request or $runtime.identifier == $runtime_request) |
        select($runtime_request != "" or ($runtime.identifier | test(
          if $device == "duo" then "SimRuntime[.]iOS-[0-9-]+(-iPhone[0-9]+-[0-9]+)?$"
          else "SimRuntime[.]iOS-[0-9-]+$" end))) |
        $types.devicetypes[] as $type |
        select(any($runtime.supportedDeviceTypes[]?; .identifier == $type.identifier)) |
        select($type_request == "" or $type.name == $type_request or $type.identifier == $type_request) |
        select($type_request != "" or
          ($type.identifier | test("SimDeviceType[.]iPhone-[0-9]+$"))) |
        {
          runtime: $runtime.identifier,
          deviceType: $type.identifier,
          runtimeVersion: ($runtime.version | split(".") | map(tonumber)),
          deviceModel: (($type.identifier | capture("iPhone-(?<model>[0-9]+)$") | .model | tonumber) // 0)
        }
      ] |
      sort_by([.runtimeVersion, .deviceModel]) |
      if length > 0 then .[-1] else error("no compatible installed iOS runtime and device type") end
    ') || die "no installed iOS runtime/device type matches ${RUNTIME_REQUEST:-default} and ${DEVICE_TYPE_REQUEST:-default}"
  DEVICE_TYPE=$(jq -r '.deviceType' <<<"$config")
  RUNTIME=$(jq -r '.runtime' <<<"$config")
}

pool_name() {
  printf '%s%s-%s' "$PREFIX" "$MEMBER_STEM" "$1"
}

# A prefix alone is not ownership: pool- must not match pool-ipad- or a user's
# unrelated pool-notes simulator. Only exact fixed member names are managed.
# Members of every device kind under this prefix count, so an orphaned Duo is
# recovered by an iPhone run and vice versa.
is_pool_member_name() {
  local name=$1 stem size index
  for stem in iphone duo; do
    [[ $name == "${PREFIX}${stem}-"* ]] || continue
    index=${name#"${PREFIX}${stem}-"}
    [[ $index =~ ^[1-9][0-9]*$ ]] || continue
    if [[ $stem == iphone ]]; then size=$IPHONE_POOL_SIZE; else size=$DUO_POOL_SIZE; fi
    ((index <= size)) && return 0
  done
  return 1
}

lease_file() {
  printf '%s/%s' "$LEASE_DIR" "$1"
}

device_lock_file() {
  printf '%s/%s.lock' "$LOCK_DIR" "$1"
}

lease_pid() {
  jq -er '.pid | select(type == "number" and . > 0)' "$(lease_file "$1")" 2>/dev/null
}

# A per-lease token. The guard shims let a simctl call on a leased sim through
# only from a process whose SIM_LEASE_TOKEN matches the lease record. It keeps
# out mistakes (a stale UDID, a helper outside the lease), not a determined
# caller of the same macOS user, who can read the record.
new_lease_token() {
  od -An -N16 -tx1 /dev/urandom | tr -d ' \n'
}

# How many calls (simctl, xcodebuild) the guard refused on this lease's sim.
report_refusals() {
  local count
  [[ -n $CURRENT_TOKEN && -f $STATE_DIR/guard.log ]] || return 0
  # Lines with a fifth field record calls the guard let through, not refusals.
  count=$(grep -F -- "$CURRENT_TOKEN" "$STATE_DIR/guard.log" | grep -vcF -- $'\tallowed: ' || true)
  if [[ $count =~ ^[1-9][0-9]*$ ]]; then
    log "warning: refused $count calls on this sim from outside the lease (see $STATE_DIR/guard.log)"
  fi
}

lease_live() {
  local udid=$1 pid
  [[ -f $(lease_file "$udid") ]] || return 1
  pid=$(lease_pid "$udid") || return 1
  kill -0 "$pid" 2>/dev/null
}

# The device flock is authoritative: once acquired, no live holder can own the
# lease record. This also recovers if the dead holder's PID has been reused.
reclaim_lease_locked() {
  local udid=$1 file pid
  file=$(lease_file "$udid")
  [[ -e $file ]] || return 1
  pid=$(lease_pid "$udid" 2>/dev/null || printf 'unknown')
  log "stale lease for $udid (PID $pid); reclaiming"
  rm -f "$file"
}

write_lease() {
  local state=$1 file tmp
  file=$(lease_file "$CURRENT_UDID")
  tmp=$file.tmp.$$
  jq -n --arg udid "$CURRENT_UDID" --arg name "$CURRENT_NAME" \
    --arg state "$state" --arg started "$CURRENT_STARTED" --argjson pid "$$" \
    --arg token "$CURRENT_TOKEN" \
    '{udid: $udid, name: $name, pid: $pid, state: $state, started: $started, token: $token}' >"$tmp"
  mv "$tmp" "$file"
}

remove_user_apps() {
  local udid=$1 plist bundle bundles rc=0
  plist=$(mktemp "${TMPDIR:-/tmp}/sim-lease-apps.XXXXXX") || return 1
  if xcrun simctl listapps "$udid" >"$plist"; then
    if bundles=$(plutil -convert json -o - "$plist" | jq -r 'keys[]'); then
      while IFS= read -r bundle; do
        [[ -n $bundle && $bundle != com.apple.* ]] || continue
        log "uninstalling $bundle from $udid"
        xcrun simctl uninstall "$udid" "$bundle" || rc=1
      done <<<"$bundles"
    else
      log "warning: cannot decode user apps on $udid"
      rc=1
    fi
  else
    log "warning: cannot list user apps on $udid"
    rc=1
  fi
  rm -f "$plist"
  return "$rc"
}

clean_contents() {
  local udid=$1 rc=0
  assert_unprotected_udid "$udid"
  remove_user_apps "$udid" || rc=1
  xcrun simctl keychain "$udid" reset || rc=1
  # A lease may switch to dark mode; the next one starts in light mode.
  xcrun simctl ui "$udid" appearance light || rc=1
  if ! "$SIMSLIM" verify "$udid"; then
    log "warning: simslim verification failed for $udid; run init again before reuse"
    rc=1
  fi
  return "$rc"
}

# The caller must hold the device lease/lock and establish that this is a pool UDID.
cleanup_device() {
  local udid=$1 rc=0
  assert_unprotected_udid "$udid"
  log "cleaning pool sim $udid"
  clean_contents "$udid" || rc=1
  xcrun simctl shutdown "$udid" || rc=1
  return "$rc"
}

release_current() {
  local rc=$? cleanup_rc=0
  trap - EXIT INT TERM HUP
  set +e
  if [[ -n $CURRENT_UDID ]]; then
    # The caller may be gone: a dropped SSH session closes our output pipes.
    # SIGPIPE is ignored, so a failed write shows it; then clean up silently.
    exec 1>&2
    if ! log "releasing $CURRENT_NAME ($CURRENT_UDID)"; then
      exec 1>/dev/null 2>&1
    fi
    # The guard lets argent's daemon in only while the lease is running.
    write_lease releasing
    if [[ $CURRENT_CLEANUP == stock ]]; then
      log "shutting down stock pool sim $CURRENT_UDID"
      assert_unprotected_udid "$CURRENT_UDID"
      xcrun simctl shutdown "$CURRENT_UDID" || cleanup_rc=$?
    else
      cleanup_device "$CURRENT_UDID" || cleanup_rc=$?
    fi
    report_refusals
    rm -f "$(lease_file "$CURRENT_UDID")"
    flock -u 8
    exec 8>&-
    log "released $CURRENT_NAME ($CURRENT_UDID)"
    CURRENT_UDID=
  fi
  exec 9>&-
  if [[ $rc -eq 0 && $cleanup_rc -ne 0 ]]; then
    rc=$cleanup_rc
  fi
  exit "$rc"
}

install_cleanup_trap() {
  # Without this, the first write after the caller's pipes close (a dropped SSH
  # session) kills sim-lease before its EXIT trap can clean the sim. A failed
  # write is an error instead, which still ends in release_current.
  trap '' PIPE
  trap release_current EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

report_external_booted() {
  local json=$1
  while IFS= read -r device; do
    local name udid
    name=$(jq -r '.name' <<<"$device")
    udid=$(jq -r '.udid' <<<"$device")
    if is_protected_udid "$udid"; then
      log "protected booted sim (left untouched): $name ($udid)"
    elif is_pool_member_name "$name"; then
      if ! lease_live "$udid"; then
        log "orphan pool sim: $name ($udid)"
      fi
    else
      log "external/orphan booted sim (left untouched): $name ($udid)"
    fi
  done < <(flatten_devices <<<"$json")
}

clean_pool_orphans() {
  local json=$1 device name udid
  # Refuse ambiguous names before cleaning any orphan. The booted-only list is
  # not enough: a duplicate could be shut down and therefore absent from it.
  while IFS= read -r device; do
    name=$(jq -r '.name' <<<"$device")
    udid=$(jq -r '.udid' <<<"$device")
    is_protected_udid "$udid" && continue
    is_pool_member_name "$name" || continue
    find_pool_device "$name" >/dev/null || die "cannot resolve pool sim $name"
  done < <(flatten_devices <<<"$json")

  while IFS= read -r device; do
    name=$(jq -r '.name' <<<"$device")
    udid=$(jq -r '.udid' <<<"$device")
    is_protected_udid "$udid" && continue
    is_pool_member_name "$name" || continue
    exec 6<>"$(device_lock_file "$udid")"
    if ! flock -n 6; then
      # A running holder owns this lock. Never infer staleness from a snapshot.
      exec 6>&-
      continue
    fi
    reclaim_lease_locked "$udid" || true
    cleanup_device "$udid" || log "warning: orphan cleanup failed for $name ($udid)"
    flock -u 6
    exec 6>&-
  done < <(flatten_devices <<<"$json")
}

booted_count() {
  jq '[.devices[]? | .[] | select(.state == "Booted")] | length' <<<"$1"
}

active_count() {
  jq '[.devices[]? | .[] | select(.state != "Shutdown")] | length' <<<"$1"
}

wait_for_boot_slot() {
  local json active_json count
  while true; do
    json=$(booted_devices_json) || die "cannot list booted simulators"
    if [[ $CAPACITY_ANNOUNCED -eq 0 ]]; then
      report_external_booted "$json"
      CAPACITY_ANNOUNCED=1
    fi
    clean_pool_orphans "$json"
    active_json=$(all_devices_json) || die "cannot count active simulators"
    count=$(host_active_count "$active_json") || die "cannot count active simulators"
    if ((count < MAX_BOOTED)); then
      return 0
    fi
    if [[ $CAPACITY_WAITING -eq 0 ]]; then
      log "boot limit reached ($count/$MAX_BOOTED); waiting in the machine-wide queue"
      CAPACITY_WAITING=1
    fi
    sleep "$POLL_INTERVAL"
  done
}

find_pool_device() {
  local name=$1 json
  local -a matches
  json=$(all_devices_json) || return 1
  mapfile -t matches < <(flatten_devices <<<"$json" | jq -c --arg name "$name" 'select(.name == $name)')
  ((${#matches[@]} <= 1)) || die "multiple simulators are named $name; refusing to choose one"
  if ((${#matches[@]} == 1)); then
    printf '%s\n' "${matches[0]}"
  fi
}

validate_pool_device() {
  local device=$1 name=$2 actual_type actual_runtime
  actual_type=$(jq -r '.deviceTypeIdentifier // empty' <<<"$device")
  actual_runtime=$(jq -r '.runtimeIdentifier // empty' <<<"$device")
  [[ $actual_type == "$DEVICE_TYPE" ]] || die "$name has device type $actual_type, expected $DEVICE_TYPE; use a separate SIM_LEASE_PREFIX"
  [[ $actual_runtime == "$RUNTIME" ]] || die "$name has runtime $actual_runtime, expected $RUNTIME; use a separate SIM_LEASE_PREFIX"
}

cmd_init() {
  local i name device udid count json active_json
  validate_settings
  resolve_config
  ensure_state
  install_cleanup_trap
  exec 9<>"$QUEUE_LOCK"
  flock -x 9
  log "initializing $POOL_SIZE sims ($DEVICE_TYPE, $RUNTIME)"

  for ((i = 1; i <= POOL_SIZE; i++)); do
    name=$(pool_name "$i")
    device=$(find_pool_device "$name")
    if [[ -n $device ]]; then
      validate_pool_device "$device" "$name"
      udid=$(jq -r '.udid' <<<"$device")
      assert_unprotected_udid "$udid"
      exec 6<>"$(device_lock_file "$udid")"
      if ! flock -n 6; then
        exec 6>&-
        die "$name has a live lease; init cannot change it"
      fi
      flock -u 6
      exec 6>&-
    fi
  done

  for ((i = 1; i <= POOL_SIZE; i++)); do
    name=$(pool_name "$i")
    device=$(find_pool_device "$name")
    if [[ -z $device && -n $CLONE_FROM ]]; then
      udid=$(clone_from_protected "$CLONE_FROM" "$name")
      device=$(find_pool_device "$name")
      [[ -n $device ]] || die "the clone $udid does not list as $name in the default set"
      validate_pool_device "$device" "$name"
    elif [[ -z $device ]]; then
      udid=$(xcrun simctl create "$name" "$DEVICE_TYPE" "$RUNTIME") || die "cannot create $name"
      log "created $name ($udid)"
    else
      udid=$(jq -r '.udid' <<<"$device")
    fi
    assert_unprotected_udid "$udid"
    while true; do
      json=$(booted_devices_json) || die "cannot list booted simulators"
      report_external_booted "$json"
      clean_pool_orphans "$json"
      active_json=$(all_devices_json) || die "cannot count active simulators"
      count=$(host_active_count "$active_json") || die "cannot count active simulators"
      ((count < MAX_BOOTED)) && break
      log "boot limit reached ($count/$MAX_BOOTED); waiting to slim $name"
      sleep "$POLL_INTERVAL"
    done
    exec 8<>"$(device_lock_file "$udid")"
    flock -x 8
    reclaim_lease_locked "$udid" || true
    CURRENT_UDID=$udid
    CURRENT_NAME=$name
    "$SIMSLIM" on "$udid"
    "$SIMSLIM" verify "$udid"
    cleanup_device "$udid"
    CURRENT_UDID=
    flock -u 8
    exec 8>&-
  done
  log "pool ready; all pool sims are shut down"
}

cmd_run() {
  local command=("$@") i name device udid state device_wait=0
  ((${#command[@]} > 0)) || die "run needs a command after --"
  validate_settings
  resolve_config
  ensure_state
  install_cleanup_trap

  # The queue is held through waiting and boot, but not while COMMAND runs.
  # Cleanups only need their device lock, so they can free capacity for a waiter.
  exec 9<>"$QUEUE_LOCK"
  flock -x 9
  while [[ -z $CURRENT_UDID ]]; do
    wait_for_boot_slot

    for ((i = 1; i <= POOL_SIZE; i++)); do
      name=$(pool_name "$i")
      device=$(find_pool_device "$name")
      [[ -n $device ]] || die "$name is missing; run sim-lease init with the same pool settings first"
      validate_pool_device "$device" "$name"
      udid=$(jq -r '.udid' <<<"$device")
      assert_unprotected_udid "$udid"
      exec 8<>"$(device_lock_file "$udid")"
      if ! flock -n 8; then
        exec 8>&-
        continue
      fi
      reclaim_lease_locked "$udid" || true
      state=$(jq -r '.state' <<<"$device")
      if [[ $state == Booted ]]; then
        cleanup_device "$udid"
      fi
      CURRENT_UDID=$udid
      CURRENT_NAME=$name
      CURRENT_STARTED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      CURRENT_TOKEN=$(new_lease_token)
      [[ $CURRENT_TOKEN =~ ^[0-9a-f]{32}$ ]] || die "cannot create a lease token"
      # sim-lease's own simctl calls on the sim (and simslim's) pass the guard.
      export SIM_LEASE_TOKEN=$CURRENT_TOKEN
      write_lease booting
      break
    done
    if [[ -z $CURRENT_UDID ]]; then
      if [[ $device_wait -eq 0 ]]; then
        log "all pool sims are still leased; waiting for a device"
        device_wait=1
      fi
      sleep "$POLL_INTERVAL"
    fi
  done

  log "booting $CURRENT_NAME ($CURRENT_UDID) with SIM_UDID"
  assert_unprotected_udid "$CURRENT_UDID"
  device=$(find_pool_device "$CURRENT_NAME") || die "cannot reread $CURRENT_NAME"
  if [[ $(jq -r '.state' <<<"$device") != Booted ]]; then
    xcrun simctl boot "$CURRENT_UDID"
  fi
  xcrun simctl bootstatus "$CURRENT_UDID" -b
  # Also clean on entry: a crashed holder may have left apps/keychain behind
  # even if another actor subsequently shut the simulator down.
  clean_contents "$CURRENT_UDID"
  write_lease running
  flock -u 9
  exec 9>&-
  log "leased $CURRENT_NAME to PID $$"

  set +e
  # COMMAND gets the default SIGPIPE disposition back.
  (
    trap - PIPE
    export SIM_UDID="$CURRENT_UDID" SIM_LEASE_DEVICE="$CURRENT_NAME"
    if [[ -n $GUARD_DIR ]]; then
      export PATH="$GUARD_DIR:$PATH"
    fi
    exec "${command[@]}"
  ) 8>&- 9>&-
  local rc=$?
  set -e
  exit "$rc"
}

cmd_undo() {
  local requested=$1 i name device udid found_name='' status_json
  validate_settings
  assert_unprotected_udid "$requested"
  resolve_config
  ensure_state
  for ((i = 1; i <= POOL_SIZE; i++)); do
    name=$(pool_name "$i")
    device=$(find_pool_device "$name")
    [[ -n $device ]] || continue
    udid=$(jq -r '.udid' <<<"$device")
    if [[ ${udid^^} == "${requested^^}" ]]; then
      found_name=$name
      break
    fi
  done
  [[ -n $found_name ]] || die "$requested is not a member of the selected pool; refusing undo"

  install_cleanup_trap
  exec 9<>"$QUEUE_LOCK"
  flock -x 9
  wait_for_boot_slot
  exec 8<>"$(device_lock_file "$udid")"
  if ! flock -n 8; then
    exec 8>&-
    die "$found_name has a live lease; undo cannot change it"
  fi
  reclaim_lease_locked "$udid" || true
  CURRENT_UDID=$udid
  CURRENT_NAME=$found_name
  if [[ $UNDO_STOCK -eq 1 ]]; then
    CURRENT_CLEANUP=stock
    "$SIMSLIM" off "$udid"
    status_json=$("$SIMSLIM" status "$udid" --json)
    jq -e '.managedDisabled == 0' <<<"$status_json" >/dev/null || die "simulator is not stock after undo"
    "$SIMSLIM" status "$udid"
    return
  fi
  # Leave the member as run expects it: slim and verified, then (on exit) clean
  # and shut down, exactly like the end of a lease.
  log "resetting $found_name ($udid) for reuse"
  "$SIMSLIM" on "$udid"
  "$SIMSLIM" verify "$udid"
}

cmd_status() {
  local i name device udid pid state lease json active_json booted active protected_json
  validate_settings
  resolve_config
  printf 'Pool: prefix=%s device=%s size=%s device-type=%s runtime=%s\n' "$PREFIX" "$DEVICE" "$POOL_SIZE" "$DEVICE_TYPE" "$RUNTIME"
  for ((i = 1; i <= POOL_SIZE; i++)); do
    name=$(pool_name "$i")
    device=$(find_pool_device "$name")
    if [[ -z $device ]]; then
      printf '  %s MISSING\n' "$name"
      continue
    fi
    udid=$(jq -r '.udid' <<<"$device")
    state=$(jq -r '.state' <<<"$device")
    if is_protected_udid "$udid"; then
      printf '  %s %s %s PROTECTED (never touched)\n' "$name" "$udid" "$state"
      continue
    fi
    lease=free
    if [[ -f $(lease_file "$udid") ]]; then
      pid=$(lease_pid "$udid" 2>/dev/null || printf 'unknown')
      if lease_live "$udid"; then
        lease="leased pid=$pid"
      else
        lease="STALE pid=$pid"
      fi
    fi
    printf '  %s %s %s %s\n' "$name" "$udid" "$state" "$lease"
  done

  active_json=$(all_devices_json) || die "cannot count active simulators"
  active=$(host_active_count "$active_json") || die "cannot count active simulators"
  printf 'Active (not Shutdown): %s (configured cap %s; all sims counted, protected set included)\n' "$active" "$MAX_BOOTED"
  json=$(booted_devices_json) || die "cannot list booted simulators"
  protected_json=$(protected_set_json) || die "cannot list the protected set"
  booted=$(($(booted_count "$json") + $(booted_count "$protected_json")))
  printf 'Booted: %s\n' "$booted"
  while IFS= read -r device; do
    [[ $(jq -r '.state' <<<"$device") == Booted ]] || continue
    printf '  %s %s PROTECTED SET (never touched)\n' "$(jq -r '.name' <<<"$device")" "$(jq -r '.udid' <<<"$device")"
  done < <(flatten_devices <<<"$protected_json")
  while IFS= read -r device; do
    name=$(jq -r '.name' <<<"$device")
    udid=$(jq -r '.udid' <<<"$device")
    if is_protected_udid "$udid"; then
      printf '  %s %s PROTECTED (never touched)\n' "$name" "$udid"
    elif is_pool_member_name "$name"; then
      if lease_live "$udid"; then
        printf '  %s %s leased (not orphan)\n' "$name" "$udid"
      else
        printf '  %s %s ORPHAN pool sim\n' "$name" "$udid"
      fi
    else
      printf '  %s %s ORPHAN/EXTERNAL (never touched)\n' "$name" "$udid"
    fi
  done < <(flatten_devices <<<"$json")
}

COMMAND=${1:-}
if [[ $COMMAND == --help || $COMMAND == -h ]]; then
  usage
  exit 0
fi
[[ -n $COMMAND ]] || {
  usage >&2
  exit 2
}
shift

while (($#)); do
  case $1 in
    --device)
      (($# >= 2)) || die "--device needs a value (iphone or duo)"
      DEVICE=$2
      shift 2
      ;;
    --device-type)
      (($# >= 2)) || die "--device-type needs a value"
      DEVICE_TYPE_REQUEST=$2
      DEVICE_TYPE_FLAG=$2
      shift 2
      ;;
    --runtime)
      (($# >= 2)) || die "--runtime needs a value"
      RUNTIME_REQUEST=$2
      shift 2
      ;;
    --pool-size)
      (($# >= 2)) || die "--pool-size needs a value"
      POOL_SIZE_FLAG=$2
      shift 2
      ;;
    --max-booted)
      (($# >= 2)) || die "--max-booted needs a value"
      if [[ $COMMAND == run ]]; then
        log "ignoring --max-booted for run; use the shared SIM_LEASE_MAX_BOOTED configuration"
      else
        MAX_BOOTED=$2
      fi
      shift 2
      ;;
    --stock)
      [[ $COMMAND == undo ]] || die "--stock is only valid for undo"
      UNDO_STOCK=1
      shift
      ;;
    --dry-run)
      [[ $COMMAND == protect-migrate || $COMMAND == protect-undo ]] ||
        die "--dry-run is only valid for protect-migrate and protect-undo"
      DRY_RUN=1
      shift
      ;;
    --clone-from)
      [[ $COMMAND == init ]] || die "--clone-from is only valid for init"
      (($# >= 2)) || die "--clone-from needs the UDID of a simulator in the protected set"
      CLONE_FROM=$2
      shift 2
      ;;
    --)
      shift
      break
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      break
      ;;
  esac
done

select_device

# These end in sim-lease's own deletes of protected UDIDs past the guard, or
# copy one's data: never from inside a lease.
if [[ -n ${SIM_LEASE_TOKEN:-} ]] &&
  [[ $COMMAND == protect-migrate || $COMMAND == protect-undo || -n $CLONE_FROM ]]; then
  die "$COMMAND${CLONE_FROM:+ --clone-from} cannot run inside a sim-lease lease (SIM_LEASE_TOKEN is set); run it from a shell outside any lease"
fi

case $COMMAND in
  init)
    (($# == 0)) || die "init takes no positional arguments"
    cmd_init
    ;;
  run)
    (($# > 0)) || die "run requires -- followed by a command"
    cmd_run "$@"
    ;;
  status)
    (($# == 0)) || die "status takes no positional arguments"
    cmd_status
    ;;
  undo)
    (($# == 1)) || die "undo takes exactly one pool UDID"
    cmd_undo "$1"
    ;;
  protect-migrate)
    (($# == 0)) || die "protect-migrate takes no positional arguments"
    cmd_protect migrate
    ;;
  protect-undo)
    (($# == 0)) || die "protect-undo takes no positional arguments"
    cmd_protect undo
    ;;
  *)
    die "unknown command: $COMMAND (expected init, run, status, undo, protect-migrate, or protect-undo)"
    ;;
esac
