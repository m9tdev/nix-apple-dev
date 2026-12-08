# Shared, slim iOS simulator leases (`sim-lease`)

`sim-lease` lets independent projects share a fixed set of reusable iOS
simulators on one Mac. It prevents the usual failure mode of CI creating and
booting another simulator for every job:

- a host-wide queue allows at most **two active simulators** by default,
  counting every simulator visible to `simctl` whose state is not `Shutdown`
  (`Booting` and other transitional states count too), not just pool members,
  and those of the [protected device set](#the-protected-device-set);
- the bundled, private `simslim` binary disables unneeded background daemons in
  each pool simulator;
- a lease exports the simulator UDID to the test command and always cleans and
  shuts down the simulator afterwards;
- stale leases are recovered through device-lock ownership; PID liveness is
  diagnostic and used for the `STALE` status label, not for mutation safety;
- `xcrun`, `simctl` and `xcodebuild` guard shims refuse simctl calls and
  xcodebuild destinations on a leased simulator from outside its lease, except
  for argent's daemon working for that lease, and refuse every call naming a
  protected simulator
  (see [Guard against use outside a lease](#guard-against-use-outside-a-lease));
- the protected simulators can live in their own device set, out of sight of
  every tool that uses the default set
  (see [The protected device set](#the-protected-device-set)).

The tool is a plain Bash CLI. It does not depend on a particular CI system or
automation tool. Packages are available for `aarch64-darwin`; Xcode and an
installed iOS Simulator runtime are required.

## Install or run without installing

```sh
# Run directly; nothing is added to a profile.
nix run github:m9tdev/nix-apple-dev#sim-lease -- --help

# Or install it in the user's Nix profile: this adds sim-lease and the
# xcrun/simctl/xcodebuild guard shims, which then guard every shell of that user.
nix profile install github:m9tdev/nix-apple-dev#sim-lease
```

The upstream `simslim` binary is an internal implementation dependency, called
by its Nix store path. It is not exported as a flake package/app/overlay and is
not added to the command's PATH. Consequently its fleet-wide and destructive
commands are not exposed by this flake.

## One-time pool setup

```sh
sim-lease init
sim-lease status
```

By default this creates two simulators named `pool-iphone-1` and
`pool-iphone-2`, using the highest-numbered base iPhone device type supported by
the newest compatible, generally available installed iOS runtime. It runs `simslim on` and
`simslim verify` for each, then shuts it down. Existing matching pool members
are reused; missing ones are created. `init` refuses to change a simulator with
a live lease.

A normal `run` **never creates a simulator**. Use a separate prefix when a
different device type or runtime is wanted; one prefix cannot contain two
configurations under the same names. For example:

```sh
SIM_LEASE_PREFIX=pool-ipad- \
SIM_LEASE_DEVICE_TYPE='iPad (A16)' \
  sim-lease init --pool-size 2
```

Only use a prefix owned by this pool. Prefixes must start with `pool-`; the
safety checks and cleanup below apply only to exact `${prefix}iphone-N` member
names where `N` is within the configured pool size. In particular, the default
`pool-` prefix does not claim `pool-ipad-…`, differently named simulators, or
pool-looking numbers above the configured size.

## Request an iPhone Duo

The same prefix can also hold a separate iPhone Duo pool, one simulator named
`pool-duo-1` by default. Select it with `--device duo` on every command; without
the flag, every command keeps using the iPhone pool exactly as before.

```sh
# One-time setup of the Duo member (also counted against the boot cap).
sim-lease init --device duo
sim-lease status --device duo

# Lease it for a test.
sim-lease run --device duo -- sh -c \
  'xcodebuild test -scheme MyApp -destination "platform=iOS Simulator,id=$SIM_UDID"'
```

`--device duo` always uses the `com.apple.CoreSimulator.SimDeviceType.iPhone-Duo`
device type, so it cannot be combined with `--device-type`, and a host-wide
`SIM_LEASE_DEVICE_TYPE` does not apply to it. iPhone Duo needs Apple's
device-specific simulator runtime (for example
`com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4`, listed as `iOS 27.2`
by `xcrun simctl list runtimes`); `sim-lease` selects the newest installed
runtime that supports the Duo. `--runtime` still narrows that choice.

The Duo pool follows the same rules as the iPhone pool: it is slimmed by `init`,
cleaned and shut down after each lease, and never created, erased, or deleted
by `run`. The active-simulator cap is shared: with the default cap of two, any
mix of iPhone and Duo leases (and other booted simulators) totals at most two,
and further requests of either kind wait in the same queue. Orphaned members of
either kind under the prefix are recovered by the next `run` of any kind.

Do not boot a hand-made Duo simulator for tests; a manually created base Duo
simulator is protected (below) and left alone. Size the Duo pool with
`--pool-size` or `SIM_LEASE_DUO_POOL_SIZE` (default `1`).

## Run a test

```sh
sim-lease run -- sh -c \
  'xcodebuild test -scheme MyApp -destination "platform=iOS Simulator,id=$SIM_UDID"'
```

`run` leases a free pool member, boots it, verifies its `simslim` state, and
exports these variables to the command:

| Variable | Value |
|---|---|
| `SIM_UDID` | UDID of the leased simulator; use this in the test destination |
| `SIM_LEASE_DEVICE` | Pool name, such as `pool-iphone-1` |
| `SIM_LEASE_TOKEN` | This lease's token; the guard shims let calls on the leased sim through only with it |

The command also runs with the guard shims first on `PATH`, so its own
`xcrun simctl …` and `simctl …` calls on `$SIM_UDID` work as usual.

The command's exit status is preserved. Before the command starts, and again in
an EXIT/HUP/INT/TERM trap afterwards, `sim-lease` uninstalls non-Apple user
apps, resets the keychain, resets the UI appearance to light (a lease that
switches to dark mode does not hand it to the next one), and verifies that the
slim launchd overrides are still present. Afterwards it also shuts down the simulator and releases the
lease. Entry cleaning covers a stale simulator that somebody shut down after a
holder crashed. Exit cleaning and shutdown happen even when the test fails.
Cleanup does not use `simctl erase`, so it does not depend on erase preserving
host-side launchd state.

Scripts must drive a leased simulator from inside `sim-lease run` (or with that
lease's `SIM_LEASE_TOKEN`), never with a UDID saved from an earlier lease: the
guard refuses such calls (`simctl openurl`, `simctl ui … appearance`, and every
other subcommand) with exit status 77.

If the caller goes away mid-run, for example when an SSH session without a
terminal drops and its output pipes close, the command typically dies of
`SIGPIPE`. `sim-lease` itself ignores `SIGPIPE` (the command gets the default
back), so it still cleans and shuts down the simulator and releases the lease,
with its remaining output discarded.

If a holder is killed with `SIGKILL`, its trap cannot run: the simulator stays
booted and `status` shows it `STALE` and `ORPHAN`. Its device lock is released
by the kernel. The next `run` of any kind acquires that lock and reclaims the
lease record, then cleans and shuts down the stale pool member before counting
active simulators, so a stale member never holds a slot of the boot cap. It
then leases a member as usual. The PID in the record is diagnostic: `status`
labels a dead PID `STALE`, while lock ownership—not a possibly reused PID—
decides whether recovery may mutate a sim. A member whose lock is still held
(by a live holder, or by any process that inherited the lock) is never taken.
`sim-lease undo` (below) resets one member by hand without waiting for a run.

Before booting, `run` executes `xcrun simctl list devices booted --json`. It
reports external booted simulators and orphaned pool members. It cleans and
shuts down only orphaned exact members (`iphone-N` or `duo-N`) of the prefix's pools. **It never shuts
down, erases, uninstalls from, or deletes a non-pool simulator.** Other pool
prefixes and even differently named `pool-…` devices are external too. The
script has no simulator-delete command and never deletes a simulator or runtime.

## Guard against use outside a lease

A pool simulator belongs to its lease while the lease runs. A process outside
it, for example a helper of a session whose own lease is still queued, or a
script that read a UDID saved by an earlier lease, must not install apps on it,
send it input, build onto it, or shut it down. The package therefore ships
three shims next to `sim-lease`: `bin/xcrun`, `bin/simctl` (`simctl ARGS` runs
`xcrun simctl ARGS`) and `bin/xcodebuild`. Each `run` gives its lease a random
token, stores it in the lease record under `$SIM_LEASE_STATE_DIR`, and exports
it to its command as `SIM_LEASE_TOKEN`.

Whether or not a lease is live, a simctl call or xcodebuild destination that
names a [protected simulator](#protected-non-pool-udids), by UDID (any case)
or by name, fails with exit status 77, from any process, lease holders
included.

While any lease is live, a simctl call through a shim:

- on a leased UDID (any case) or pool name, without that lease's token, fails
  with exit status 77 and a message naming the sim, the holder PID and the
  remedy;
- on the target `booted` or `all`, fails the same way from any process: either
  can resolve to a leased simulator. Use an explicit UDID (`$SIM_UDID`);
- otherwise passes through unchanged, as does every other `xcrun` tool.
  `simctl list` (where `booted` is a filter), simulators outside the pool, free
  pool members, and everything when no lease is live are not affected.

`xcodebuild` (run directly, or as `xcrun xcodebuild`) is checked the same way
by every one of its `-destination` specifiers (`-destination SPEC` or
`-destination=SPEC`, also spelled with `--`): an `id=` naming a leased UDID,
or a `name=` naming a leased pool sim, without that lease's token, fails with
exit status 77. A value may be in one pair of quotes (`id="UDID"`). UDIDs
match in any case; names match exactly, because simulator names are
case-sensitive (`name=Pool-Iphone-1` is a different simulator, if one
exists). A destination without a device
(`generic/platform=iOS`), other simulators, and every other xcodebuild call
pass unchanged to the next `xcodebuild` on `PATH`. Inside a lease, build and
test with `-destination "platform=iOS Simulator,id=$SIM_UDID"`.

```text
sim-lease-guard: refusing 'simctl install 11111111-…': pool-iphone-1 (11111111-…) is leased to sim-lease PID 4242 since 2026-01-01T00:00:00Z, and this process does not hold that lease.
sim-lease-guard: use a pool simulator only inside 'sim-lease run -- COMMAND', through the SIM_UDID it exports; a UDID saved by an earlier lease is stale.
```

Refusals are appended to `$SIM_LEASE_STATE_DIR/guard.log`, and when a lease
ends `sim-lease` warns how many calls (simctl and xcodebuild) on its sim were
refused.

### Argent's daemon

[Argent](https://github.com/software-mansion/argent) (npm
`@swmansion/argent`), a simulator automation tool, runs `xcrun simctl` from a
long-lived daemon (`node …/node_modules/@swmansion/argent/dist/tool-server.cjs
start`). The daemon outlives the lease it was started in and serves later
ones, so its environment holds an earlier lease's `SIM_LEASE_TOKEN`, or none,
and the guard would refuse every call it makes on the current lease's sim
(for example `simctl spawn UDID defaults write com.apple.Accessibility
AutomationEnabled -bool true`, behind its accessibility tree). One daemon also
serves every session of the user, whichever lease they hold. The guard lets it
through when all of these hold:

- the process that ran the shim is argent's daemon: the executable file it
  runs is named `node`, with symlinks resolved (on macOS, read with
  `/usr/sbin/lsof`; on Linux, from `/proc`), and its first argument is an
  absolute path to an existing regular file (not a symlink) whose directories
  resolve to a path ending in
  `/node_modules/@swmansion/argent/dist/tool-server.cjs` (read with
  `/usr/bin/pgrep -alf` on macOS, split on spaces, so a path with spaces is not
  recognized);
- the call names a leased UDID (any case; not its pool name), that lease is
  running (not still booting or already releasing: `sim-lease` is cleaning
  the sim then), and the UDID is not protected (see below);
- the subcommand is not `erase` or `delete`;
- that lease is the only live one; or, while several leases are live, the
  call is one of those behind argent's accessibility tree (below) and a
  process of that lease is connected to the daemon.

With several live leases, only these calls can get through:

- `simctl spawn UDID defaults write com.apple.Accessibility FLAG -bool true`,
  for `AutomationEnabled`, `AccessibilityEnabled` and
  `ApplicationAccessibilityEnabled`;
- `simctl spawn UDID defaults read com.apple.Accessibility KEY` and
  `simctl spawn UDID launchctl list`;
- `simctl spawn UDID PATH ARG...`, where PATH is `bin/darwin/ax-service` or
  `bin/darwin/tvos-ax-service` of the daemon's own argent package (resolved,
  not a symlink).

and only while a process of the lease, its `sim-lease` process or a
descendant (the daemon and its own descendants left out), has a TCP connection open to one of the
daemon's listening ports (read with `/usr/sbin/lsof` and `/usr/bin/pgrep -a
-P` on macOS; on Linux, from `/proc`). Connections the daemon opens itself,
for example to Metro or an app's debugger, do not count. Argent's
command-line client and its MCP server hand each tool call to the daemon over
HTTP on 127.0.0.1 and wait for the answer, so `argent run describe --udid
"$SIM_UDID"` run by the lease's command keeps that connection open while the
daemon works on the sim.

That window is wider than one request. The guard sees connections, not
requests: an idle connection a client keeps open for its next call (HTTP
keep-alive, a second or more after each answer; for an MCP server, as long as
it keeps one open) counts too. While it is open, the daemon's accessibility
calls on that lease's sim get through whoever asked for them, another
session's request with a stale UDID included. Everything else stays refused
then: the devtools setup (`simctl spawn UDID launchctl setenv
DYLD_INSERT_LIBRARIES …`, which every daemon does on each booted sim, and the
`launchctl getenv` calls around it), other
programs, other subcommands (`boot`, `shutdown`, `install`, `uninstall`,
`rename`, …), and every call on another lease's sim. Refused calls are logged
like any other.

With one live lease, the daemon reaches its sim for any client and any call
but `erase` and `delete`, as a session that drives argent from outside its
lease (an MCP server the agent started outside `sim-lease run`) cannot be told
apart from another one.

Argent run through bun is not recognized, and its calls on a leased sim are
refused: with `bunx --bun` the daemon's executable is `bun`, not `node`, and a
package that bun runs from its cache (`~/.bun/install/cache/…`) has no
`/node_modules/` in its path. Install argent in the project's
`node_modules` (`npm install` or `bun add`), and run its client without
`--bun` (`npx argent …`, or plain `bunx argent …`), so that it starts the
daemon with `node`.

Each call let through is logged too, for audits: a `guard.log` line in the
refusal format (time, lease token, PID and parent PID, command) with a fifth
field, `allowed: argent daemon EXECUTABLE SCRIPT`, followed by `for client
PID N in this lease` when a client inside the lease let it through. The
release report counts only refusals.

No environment variable is trusted to identify the daemon: any process can set
one. The check goes by what the calling process runs, which a mistaken caller
does not imitate. A process of the same user can still pass on purpose, by
running a copy of another program named `node` with that script path as its
first argument, or by setting its process title to look like argent's command
line; it then reaches only a running lease's sim (with several leases live,
only for the accessibility calls, while a process of that lease is connected
to it), which it could reach
anyway by reading the lease record's token (see below).

The shims only see what goes through them. They guard shells whose `PATH`
finds them first: inside `sim-lease run` always, and elsewhere when the package
is installed in the user's Nix profile and that profile's `bin` comes before
`/usr/bin`, with no other `xcrun` earlier on `PATH` (check with
`type -a xcrun`). They pass everything else to the next `xcrun` on `PATH`,
skipping themselves. They do **not** see:

- `/usr/bin/xcrun`, `/usr/bin/xcodebuild`, or `simctl` inside Xcode, called
  by absolute path. A shim found through `PATH` cannot see a call that does not
  search `PATH`, so leased sims are open to such a call. The protected
  simulators are not, once they are in
  [the protected device set](#the-protected-device-set): such a call sees only
  the default set unless it names the protected one with `--set`;
- a leased command that unsets `SIM_LEASE_TOKEN`: the shims, and the refusal
  of `protect-migrate`, `protect-undo` and `init --clone-from` inside a lease,
  know a lease only by that variable, so `env -u SIM_LEASE_TOKEN sim-lease
  protect-undo` run from a lease's command is not refused;
- an `xcodebuild` run that picks a simulator on its own (no `-destination`, or
  one without `id=` or `name=`, such as `platform=iOS Simulator,OS=latest`);
- tools that talk to CoreSimulator directly rather than through `simctl`, such
  as Xcode, Simulator.app, or input tools that use Apple's private frameworks;
- a determined caller: every process of the same macOS user can read the lease
  record, token included. The guard prevents mistakes, not misuse.

Free pool members are not guarded (`init`, `undo` and orphan recovery work on
them outside any lease). They are shut down between leases, so most calls on
one fail anyway, and the next lease cleans it on entry; but a stale caller can
still boot, erase or delete a free member.

## Protected non-pool UDIDs

Protection takes precedence over every name check, even if a protected device
is renamed to an exact pool member name. The built-in list contains:

| Simulator | UDID |
|---|---|
| `GBO Wallet VM-test` | `EDD04C40-B5A6-4135-A2BB-19444D4E00B4` |
| `iPhone Duo` (base sim, not a pool member) | `E1C0D127-94F5-4FF6-B9D8-400507B67947` |

`sim-lease` never boots, shuts down, wipes, erases, slims, or deletes a
protected UDID. Booted/orphan reports label it `protected` rather than
`external/orphan`. `init`, `run`, orphan cleanup, and `undo` all enforce this
boundary. Only `protect-migrate` and `protect-undo` act on one: they move its
folder between device sets, and only while it is shut down.

The guard shims enforce it for other programs too: any simctl call or
xcodebuild destination that names a protected UDID (any case), or the exact
name of a built-in protected sim (`GBO Wallet VM-test`, `iPhone Duo`), fails with exit
status 77, with or without a live lease, unless it uses the protected device
set (below) from outside any lease and is not `erase` or `delete`. A keyword
`erase` or `delete` that would reach a protected sim is refused too (see
[Use a protected simulator by hand](#use-a-protected-simulator-by-hand)). The
pooled iPhone Duo (`pool-duo-N`, `--device duo`) is a pool member and is not
affected. Like every guard check, this covers only calls that find the shims
on `PATH`.

Add more entries for one invocation with a comma- or space-separated list:

```sh
SIM_LEASE_PROTECTED_UDIDS='AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA,BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB' \
  sim-lease status
```

The variable is additive and cannot remove built-in protections. The guard
shims read it from the environment of the process that calls them, so it
protects more UDIDs there only where it is set; names are protected only for
the built-in entries. For a permanent
site list, add full UDIDs to `PROTECTED_UDIDS` in
`pkgs/sim-lease-protected.sh` (shared by `sim-lease` and its guard shims) and
rebuild. Find a device's full UDID with
`xcrun simctl list devices --json`; do not use a name or short prefix as the
protection key.

### The protected device set

The guard shims cannot see a call to `/usr/bin/xcrun` by its absolute path.
The protected simulators are therefore moved out of the default device set
into a set of their own:

```text
~/Library/Developer/CoreSimulator/ProtectedDevices
```

This directory sits next to the default set (`~/Library/Developer/CoreSimulator/Devices`).
`simctl`, `xcodebuild`, Xcode's device list and Simulator.app all use the
default set, so after the move none of them lists a protected simulator or
accepts its UDID, whether called through the guard or by absolute path. A tool
reaches the protected set only when it names it with
`xcrun simctl --set PATH ...`. To every command inside a lease (any process
with `SIM_LEASE_TOKEN` set, so every `sim-lease run` command) the guard
refuses every subcommand on that set except a read-only `list`, which
`sim-lease` itself needs to count the set. It checks every `--set` of a call,
and recognizes the set by path or by directory: a trailing slash, a `.` or
`..` segment through existing directories, a symlink, a leading `~`, and, on a
case-insensitive filesystem, a case variant. A path through a directory that
does not exist is compared as written. `SIM_LEASE_PROTECTED_SET` overrides the
path; set it to the same value for `sim-lease` and every shell that uses the
guard.

#### How a simulator moves between device sets

`simctl` has no command that moves a device to another set, and
CoreSimulatorService (the process behind `simctl`, Xcode and Simulator.app)
scans a device set only once, when it first opens it. After that it knows
only the devices it creates, clones or deletes there itself: a device folder
copied into a set it already has open is not listed until the service
restarts, and a restart stops every running simulator. The default set is
always open. `sim-lease` therefore never relies on the service noticing a
copied folder in an open set:

- A copy is checked in a staging set: a new, hidden directory next to the
  target set (`.sim-lease-staging.*`), which the service opens for the first
  time and so scans. It must list each copy with the original's name,
  runtime, device type and state.
- `protect-migrate` renames the checked staging set to the protected set,
  which therefore must be new to the service, and deletes each original from
  the default set through `simctl delete` once the protected set lists its
  copy.
- `init --clone-from` creates the pool member in the default set through
  `simctl create` (listed at once) and fills its data folder from the base.
- `protect-undo` places the checked folders in the default set, where the
  service lists them only after its next restart; a second run then finishes.

An original is never removed until its copy is listed where it belongs, and,
for a move, holds the same files. `protect-migrate`, `protect-undo` and
`init --clone-from` refuse to run inside a lease (with `SIM_LEASE_TOKEN` set),
as they end in `sim-lease`'s own deletes of protected UDIDs past the guard.
Like the guard, this keys on `SIM_LEASE_TOKEN`; a command that unsets it is
not recognized as leased (see
[Guard against use outside a lease](#guard-against-use-outside-a-lease)).

#### Rehearse with a throwaway simulator first (required)

The tests run against a fake `simctl` that behaves like the service as
described above. Before the real move, rehearse each step on the Mac with a
throwaway simulator, in throwaway sets, and continue only if every check
passes. The built-in protected simulators are not in these sets, so the
commands report them as in neither set and leave them alone. Run it from a
shell outside any lease, with the package installed in the profile (so the
guard is on `PATH`). No restart is needed: the undo part uses a second
throwaway set that the service has never opened, which, like a restarted
service, lists the folders it finds.

Before starting, check the real state (checklist item 1 below):

```sh
test ! -e ~/Library/Developer/CoreSimulator/ProtectedDevices && echo 'no protected set yet'
xcrun simctl list devices | grep -E 'EDD04C40|E1C0D127'                # both (Shutdown)
which -a xcrun                                                         # the guard first, then /usr/bin/xcrun
df -h ~                                                                # free space
sim-lease protect-migrate --dry-run                                    # "would clone" for each copy and backup
```

Then the rehearsal. Its backups go outside `$R`, so they outlive it:

```sh
R=$(mktemp -d)
B=~/sim-lease-rehearsal-backups
mkdir -p "$R/Devices" "$B"
RUNTIME=com.apple.CoreSimulator.SimRuntime.iOS-27-2   # an installed iOS runtime
TYPE=com.apple.CoreSimulator.SimDeviceType.iPhone-17
A=$(xcrun simctl --set "$R/Devices" create rehearsal-base "$TYPE" "$RUNTIME")
mkdir -p "$R/Devices/$A/data" && echo rehearsal >"$R/Devices/$A/data/rehearsal-marker"
(cd "$R/Devices/$A" && find . | sort) >"$B/tree-before"
# macOS adds an empty com.apple.provenance attribute to copied files: leave it out.
xattrs() { (cd "$1" && xattr -lr . | grep -v ': com.apple.provenance:' | sort); }
xattrs "$R/Devices/$A" >"$B/xattr-before"
export SIM_LEASE_DEFAULT_SET=$R/Devices SIM_LEASE_PROTECTED_SET=$R/ProtectedDevices \
  SIM_LEASE_BACKUP_DIR=$B SIM_LEASE_PROTECTED_UDIDS=$A

# Migrate: A leaves the first set and lists, Shutdown, in the second.
sim-lease protect-migrate --dry-run                                    # "would clone"
sim-lease protect-migrate                                              # "cloning", twice
df -h ~                                                                # about as before
xcrun simctl --set "$R/Devices" list devices | grep -c "$A"            # 0
xcrun simctl --set "$R/ProtectedDevices" list devices | grep "$A"      # (Shutdown)
(cd "$R/ProtectedDevices/$A" && find . | sort) | diff "$B/tree-before" -   # no output
xattrs "$R/ProtectedDevices/$A" | diff "$B/xattr-before" -            # no output
xcrun simctl --set "$R/ProtectedDevices" delete "$A"; echo "exit $?"   # exit 77: the guard refuses
xcrun simctl --set "$R/ProtectedDevices" boot "$A"
xcrun simctl --set "$R/ProtectedDevices" shutdown "$A"
(cd "$R/ProtectedDevices/$A" && find . | sort) >"$B/tree-booted"       # a boot adds files

# Clone: a pool member of a throwaway prefix, created in the real default set
# (so SIM_LEASE_DEFAULT_SET is unset) and filled from A.
unset SIM_LEASE_DEFAULT_SET
SIM_LEASE_PREFIX=pool-rehearsal- sim-lease init --pool-size 1 --runtime "$RUNTIME" \
  --device-type "$TYPE" --clone-from "$A"
SIM_LEASE_PREFIX=pool-rehearsal- sim-lease status                      # pool-rehearsal-iphone-1, Shutdown
M=$(xcrun simctl list devices | sed -n 's/.*pool-rehearsal-iphone-1 (\([^)]*\)).*/\1/p')
cat ~/Library/Developer/CoreSimulator/Devices/"$M"/data/rehearsal-marker   # rehearsal (it survived init's boot)
(cd "$R/ProtectedDevices/$A" && find . | sort) | diff "$B/tree-booted" -   # A unchanged
xcrun simctl delete "$M"

# Undo, into a set the service has never opened ($R/Back): the first run places
# A there and asks for a restart; as that set is new, the second run finishes.
export SIM_LEASE_DEFAULT_SET=$R/Back
sim-lease protect-undo                                                 # asks for a restart
sim-lease protect-undo                                                 # finishes
xcrun simctl --set "$R/Back" list devices | grep "$A"                  # (Shutdown)
xcrun simctl --set "$R/ProtectedDevices" list devices | grep -c "$A"   # 0

unset SIM_LEASE_DEFAULT_SET SIM_LEASE_PROTECTED_SET SIM_LEASE_BACKUP_DIR SIM_LEASE_PROTECTED_UDIDS
xcrun simctl --set "$R/Back" delete "$A"
# Remove $R only while the real protected sims are where they were ($B stays;
# remove it by hand later):
xcrun simctl list devices | grep -E 'EDD04C40|E1C0D127'                # both (Shutdown)
if [[ $(xcrun simctl list devices | grep -cE 'EDD04C40|E1C0D127') == 2 &&
  ! -e ~/Library/Developer/CoreSimulator/ProtectedDevices ]]; then
  rm -rf "$R"
else
  echo "STOP: a real protected sim is not where it was; keep $R and $B and check by hand"
fi
```

The rehearsal passes only if all of these hold:

1. Before it starts, `~/Library/Developer/CoreSimulator/ProtectedDevices` does
   not exist and nothing has pointed `--set` at it, and `xcrun simctl list
   devices` lists EDD04C40 and E1C0D127 as Shutdown. Both still hold right
   before `rm -rf "$R"`.
2. The staging check lists A while A is still listed in `$R/Devices`: the
   same UDID in two open sets must not fail the move.
3. After the rename, `$R/ProtectedDevices` lists A as Shutdown, as a new set
   (not confused with the staging path it was), and A boots and shuts down
   there.
4. Deleting A from `$R/Devices` removes only that folder: the copy's file tree
   and its marker file match what A held before the move.
5. `which -a xcrun` shows the guard first and `/usr/bin/xcrun` after it.
   `sim-lease`'s own delete succeeds, while `xcrun simctl --set
   "$R/ProtectedDevices" delete A` from the shell exits 77.
6. The cloned member holds A's marker file, boots (`init` slims it), and keeps
   the marker after its first boot; A's folder does not change.
7. The dry run says "would clone" for every copy and backup, the move logs
   "cloning" and leaves the free space shown by `df -h ~` about where it was,
   and the copy's extended attributes match the original's once the empty
   `com.apple.provenance` that macOS adds to copies is left out. Clones need no
   free space beyond a little for new metadata; only a full copy (across
   volumes) needs the folders' size plus 1 GiB, which `sim-lease` checks first.
8. Not covered: the real undo, in which a folder placed in the open default
   set is listed after a real CoreSimulatorService restart. The rehearsal uses
   a new set in its place. That matters only if an undo is ever needed;
   rehearse it with a throwaway simulator when a reboot is convenient.

If a copy is not listed where it should be, the commands say so and stop
with every original in place: do not do the real move until that is
understood.

#### Move the protected simulators (once)

Shut both protected simulators down, check the plan, then move them. Do not
create `~/Library/Developer/CoreSimulator/ProtectedDevices` by hand or point
any tool at it before: the move needs a path the service has never opened.

```sh
xcrun simctl list devices | grep -E 'EDD04C40|E1C0D127'
sim-lease protect-migrate --dry-run
sim-lease protect-migrate
```

Copies and backups are APFS clones (`cp -c`, which keeps extended
attributes, ACLs and file flags): on one volume they share the original's
blocks and take next to no space, however large the simulator: on a Mac, a
simulator folder of about 218 MiB cloned for under 100 KiB, where a full copy
took the whole 218 MiB. As `cp -c` falls back to a full copy without saying
so, `sim-lease` checks the free space after each clone of a folder of 64 MiB
or more, and stops if it dropped by more than half the folder's size. Only
when a set or the backup folder is on another volume is a full copy made
(with `ditto`), and a backup is then a tarball. Before copying anything,
`sim-lease` adds up what the full copies and tarballs would need on each
volume and stops, changing nothing, unless that much plus 1 GiB is free. The
dry run says, for each copy and backup, whether it would clone or copy in
full, and whether the full copies fit.

`protect-migrate` handles each protected UDID found in the default set:

1. It refuses before changing anything if one of them is not `Shutdown`, or
   if one is in both sets (an interrupted move: keep the complete copy and
   remove the other by hand). If the protected set's path exists and holds
   anything but its index (`device_set.plist`) and a `.DS_Store`, it refuses
   too; an empty one (left by an undo) is replaced.
2. It copies each device folder into a new staging set and checks that the
   staging set lists each copy with the original's name, runtime, device type
   and state, and that the copy holds the same files. On a mismatch it removes
   the staging set and stops.
3. It backs up each original folder in `SIM_LEASE_BACKUP_DIR` (default
   `~/Library/Developer/CoreSimulator/sim-lease-backups`) and prints its path.
   If a backup fails, it removes the staging set and stops.
4. It checks once more that each original is still shut down (someone may
   have booted it meanwhile; if so, it removes the staging set and stops).
5. It renames the staging set to the protected set and checks that it lists
   every copy. If it does not, the service has had that path open before: it
   takes the copies away again, keeps the originals, and asks for a
   CoreSimulatorService restart (while no simulator runs) before a rerun.
6. Only then does it delete each original from the default set with
   `simctl delete`, so the service forgets it at once. It calls the real
   `xcrun` for this, past the guard, which refuses deleting a protected UDID
   to everyone else.

A rerun reports simulators already in the protected set and changes nothing.
A staging set left by an interrupted run is removed. `--dry-run` prints what
would be moved and each folder's size, and changes nothing. It holds the
`sim-lease` queue lock, so no `init` or `run` lists the sets while they
change.

#### Use a protected simulator by hand

Outside any lease, simctl works on the protected set as usual, except for
`erase` and `delete`, so none is wiped by mistake. The guard refuses them, in
any device set, lease or not:

- on a protected simulator named by UDID or name;
- on the keyword targets `all`, `booted` and `unavailable` (any case), when
  the keyword would reach a protected simulator. On the protected set it
  always would. In any other set, the default one included (before the move,
  or after `protect-undo`), it does while a protected simulator there matches
  the keyword: `all` while one is listed, `booted` while one is booted,
  `unavailable` while one is unavailable. The guard lists that set once to
  decide, and refuses if it cannot list it.

Elsewhere, for example `xcrun simctl delete unavailable` once the protected
simulators have moved, keyword calls pass as before. Pass the set before the
subcommand:

```sh
SET=~/Library/Developer/CoreSimulator/ProtectedDevices
xcrun simctl --set "$SET" list devices
xcrun simctl --set "$SET" boot EDD04C40-B5A6-4135-A2BB-19444D4E00B4
xcrun simctl --set "$SET" install EDD04C40-B5A6-4135-A2BB-19444D4E00B4 path/to/Wallet.app
xcrun simctl --set "$SET" launch EDD04C40-B5A6-4135-A2BB-19444D4E00B4 BUNDLE_ID
xcrun simctl --set "$SET" openurl EDD04C40-B5A6-4135-A2BB-19444D4E00B4 'URL'
xcrun simctl --set "$SET" shutdown EDD04C40-B5A6-4135-A2BB-19444D4E00B4
```

Run these from a shell without `SIM_LEASE_TOKEN` (not from inside
`sim-lease run`). Without `--set`, the same UDID fails: `simctl` reports an
invalid device, and the guard refuses it with exit status 77. A protected
simulator booted in its set counts against the `sim-lease` boot cap like any
other, and `status` reports it as protected. Shut it down when done.

#### Clone a pool member from a protected base

`simctl clone` works only within one device set. To build a missing pool
member from a protected simulator, for example the Duo member from the base
`iPhone Duo`, pass that base to `init`:

```sh
sim-lease init --device duo --clone-from E1C0D127-94F5-4FF6-B9D8-400507B67947
```

For each missing member, `init` creates it in the default set with
`simctl create`, with the base's device type and runtime, so the service
lists it at once under a new UDID. It copies the base's data folder (a clone,
or a full copy if it fits, as above), checks that the member lists with its name, the base's type and
runtime, and `Shutdown`, checks that the copy holds the same files as the
base's, and only then puts the copy in place of the member's data folder. If
a check fails, it deletes the member and stops. It works on the real default
set, as `init` does, so it refuses while `SIM_LEASE_DEFAULT_SET` is set.
Then it slims, cleans and shuts the member down as usual. The base must be
shut down; it is only read, and the protected set is not changed. The base's
device type and runtime must be the pool's: `init` checks that before it
creates anything, so pass `--runtime` if the base uses an older runtime than
the newest installed one, and `--device duo` for a Duo base. Members that already
exist are reused, and `--clone-from` does not apply to them. To rebuild one
from the base, delete its UDID first (see [Undo](#undo)).

#### Move them back

```sh
sim-lease protect-undo --dry-run
sim-lease protect-undo
# restart CoreSimulatorService while no simulator runs: reboot, or log out and in
sim-lease protect-undo
```

The default set is always open, so a folder placed there is listed only after
the service restarts, and the protected simulators keep their UDIDs, which
rules out creating them anew. `protect-undo` therefore takes two runs:

1. The first run checks each protected simulator (shut down, not in both
   sets), copies it into a staging set next to the default set and checks it
   there, writes a backup, checks again that it is shut down, and places the
   checked folder in the default set. It records this in
   `SIM_LEASE_BACKUP_DIR/protect-undo.pending` and asks for a restart. The
   protected copies stay in place and listed; leave them shut down.
2. After the restart, the next run checks that the record names only
   protected UDIDs, that the default set lists each placed folder unchanged,
   and that each protected copy is shut down. Then it deletes the protected
   copies with `simctl --set ... delete` (past the guard, as above). Before the
   restart it changes nothing and asks again. A record left empty by a first
   run that stopped early is reported and discarded, and the undo starts over.

The guard keeps refusing their UDIDs in the default set, as before the move.
The empty protected set directory stays; a later `protect-migrate` replaces
it, but needs another restart first, as the service still has that path
open. A backup holds one device folder, as a folder (a clone) or as a tarball.
To restore one by hand, shut every simulator down, put it back into the set's
directory under its UDID (`cp -c -R -p BACKUP SET_DIRECTORY/UDID`, or
`tar -xzf FILE -C SET_DIRECTORY`), restart CoreSimulatorService, and check
`xcrun simctl --set SET_DIRECTORY list devices`.

External programs that do not use `sim-lease` can still boot a simulator after
the capacity check. Run all simulator-launching jobs through the same queue to
enforce the cap consistently.

## Commands

```text
sim-lease init [--device iphone|duo] [--device-type TYPE] [--runtime RUNTIME] [--pool-size N] [--max-booted N] [--clone-from UDID]
sim-lease run [--device iphone|duo] [--device-type TYPE] [--runtime RUNTIME] -- COMMAND [ARG ...]
sim-lease status [--device iphone|duo] [--device-type TYPE] [--runtime RUNTIME]
sim-lease undo [--device iphone|duo] [--stock] POOL_UDID
sim-lease protect-migrate [--dry-run]
sim-lease protect-undo [--dry-run]
sim-lease --help
```

- `init`: create missing fixed pool members (or, with `--clone-from`, clone
  them from a simulator of the protected set), apply and verify `simslim`, then
  shut down each member. It uses the same boot cap and queue as `run`.
- `run`: wait for capacity and a free lease, boot, run the command (with the
  guard shims first on `PATH`), clean, shut down, and release. Two commands can run concurrently with the default cap;
  a third waits.
- `status`: read-only pool, lease, active/booted-device, and orphan report.
- `undo`: reset exactly one unprotected member of the selected pool for reuse:
  reclaim a stale lease, apply and verify `simslim`, clean it, and shut it
  down. With `--stock`, restore it to stock instead, verify zero disabled
  managed services, and shut it down (teardown). Either way it refuses live
  leases and uses the same queue and active-sim cap.
- `protect-migrate`, `protect-undo`: move the protected simulators into the
  [protected device set](#the-protected-device-set), or back.

## Environment and flags

Flags override the corresponding environment variable for that invocation.
`--device iphone|duo` (default `iphone`) selects the pool; `--pool-size` sizes
the selected pool only.

| Environment variable | Default | Meaning |
|---|---|---|
| `SIM_LEASE_PREFIX` | `pool-` | Owned pool-name prefix; must start with `pool-` |
| `SIM_LEASE_POOL_SIZE` | `2` | Number of fixed iPhone pool members, named `iphone-1..N` under the prefix |
| `SIM_LEASE_DUO_POOL_SIZE` | `1` | Number of fixed iPhone Duo pool members, named `duo-1..N` under the prefix |
| `SIM_LEASE_MAX_BOOTED` | `2` | Maximum active (`state != Shutdown`) simulators before a new pool boot; all sims count |
| `SIM_LEASE_DEVICE_TYPE` | Highest-numbered base iPhone supported by the selected runtime | Device-type name or identifier; flag: `--device-type` |
| `SIM_LEASE_RUNTIME` | Newest compatible general installed iOS runtime | Runtime name, version, or identifier; flag: `--runtime` |
| `SIM_LEASE_STATE_DIR` | `/tmp/sim-lease` | Shared queue and per-prefix lease/lock state |
| `SIM_LEASE_POLL_INTERVAL` | `2` | Seconds between capacity checks while queued |
| `SIM_LEASE_PROTECTED_UDIDS` | Empty | Additional comma- or space-separated protected UDIDs; built-ins always remain |
| `SIM_LEASE_PROTECTED_SET` | `~/Library/Developer/CoreSimulator/ProtectedDevices` | The protected simulators' device set |
| `SIM_LEASE_DEFAULT_SET` | `~/Library/Developer/CoreSimulator/Devices` | The default device set, as `protect-migrate`, `protect-undo` and `--clone-from` address it; only for tests |
| `SIM_LEASE_BACKUP_DIR` | `~/Library/Developer/CoreSimulator/sim-lease-backups` | Where `protect-migrate` and `protect-undo` back up each device folder they move: a clone of it on the same volume, else a tarball |
| `SIMSLIM_BOOT_TIMEOUT` | `10m` (upstream) | Optional timeout for `simslim on` during `init` |
| `SIMSLIM_SPAWN_TIMEOUT` | `2m` (upstream) | Optional per-launchd-transition timeout during `init` |

The queue lock is `$SIM_LEASE_STATE_DIR/queue.lock`, shared by all prefixes,
rather than living in a project checkout. Keep the state directory and
`SIM_LEASE_MAX_BOOTED` setting consistent across projects.

**Warning:** `SIM_LEASE_MAX_BOOTED` is read independently for every invocation;
it is not stored in the queue. Set it to the same value in shared host
configuration for every project and job. A single job with a larger environment
value can raise its own observed cap and overcommit the host. `--max-booted` is
accepted for `init` and configuration reports, but ignored with a warning for
`run`; that only prevents command-line flag overrides, not environment
overrides.

CoreSimulator itself is per macOS user, so every participating project must run
as that user for a common view of booted devices.

## Add it to a project's CI test steps

Initialize the pool once on the runner, not in every test job. Then replace the
project's simulator destination with the leased UDID:

```yaml
- name: iOS tests
  run: |
    nix run github:m9tdev/nix-apple-dev#sim-lease -- run -- \
      sh -c 'xcodebuild test -workspace MyApp.xcworkspace -scheme MyApp \
        -destination "platform=iOS Simulator,id=$SIM_UDID"'
```

For an npm project, the same pattern works with a test script that reads
`SIM_UDID`:

```sh
sim-lease run -- npm run test:ios
```

Do not wrap the command in another simulator launcher that boots a second
simulator. Use the exact UDID rather than a destination name such as
`iPhone 17`, which can select a non-pool device.

## Undo

`sim-lease undo` resets one pool member so that the next `run` accepts it, for
example a member left booted by a holder that died. It refuses a live lease,
reclaims a stale one, applies and verifies `simslim` (as `init` does), uninstalls
user apps, resets the keychain and the appearance, and shuts the simulator down:

```sh
sim-lease undo POOL_UDID
```

For a Duo member, pass the device too: `sim-lease undo --device duo POOL_UDID`.
`sim-lease status` lists the pool UDIDs.

### Restore a member to stock

To take slimming off a member, for example before tearing the pool down, use
the explicit `--stock` step. First stop users of the pool. Restore one pool UDID
at a time to stock, verify that zero managed launchd labels remain disabled,
and leave it shut down:

```sh
sim-lease undo --stock POOL_UDID
# expected status output: 0/N managed launchd labels disabled (stock)
```

`undo --stock` calls the private `simslim off` implementation internally; do
not try to undo slimming by erasing a simulator.

**A stock simulator no longer matches the pool's slim profile.** A later `run`
that selects it boots it, fails `simslim verify`, cleans and shuts it down, and
returns an error. If the pool remains in service, run `sim-lease undo` (without
`--stock`) or `sim-lease init` again so every member is slim and verified.
Otherwise restore every pool member to stock before tearing the pool down as
below; do not leave a mixed stock/slim pool for future runs.

Deleting devices is separate and irreversible. Only after the pool owner agrees,
delete the explicitly identified pool UDIDs, never a name pattern or `all`:

```sh
xcrun simctl delete POOL_UDID
```

Never delete protected or other projects' simulators or any installed runtime.

To stop offering the Duo pool, restore `pool-duo-1` to stock as above, delete only its UDID
(from `sim-lease status --device duo`) if wanted, and stop passing
`--device duo`. The iPhone pool is unaffected. To go back to a release without
Duo support, also remove `pool-duo-1` first: older releases treat it as an
external simulator and never clean it.
Remove the public Nix command with:

```sh
nix profile remove sim-lease
```

This also removes the `xcrun` and `simctl` guard shims. The private `simslim`
store-path dependency is not installed as a profile command and has no separate flake app/package/overlay to remove.

## Tests

The tests run against fake `xcrun`, `simslim` and `plutil` commands, so they
need no simulator and also run on Linux. From a checkout, with bash, coreutils,
util-linux (`flock`), jq, python3, GNU findutils, tar and gzip (and
shellcheck, if installed):

```sh
bash tests/sim-lease-local.sh
```

On macOS, `nix flake check` runs the same tests against the packaged command.
