#!/usr/bin/env bash
# Runs the sim-lease tests straight from a checkout, on Linux or macOS, without
# building the Nix package: it assembles the same script the package wraps,
# with simslim replaced by a stub that forwards to the test's fake ($FAKE_SIMSLIM).
# Needs bash, coreutils, util-linux (flock), jq, GNU findutils, tar, gzip and
# python3 (for a stand-in of argent's daemon); runs shellcheck if present.
#
#   bash tests/sim-lease-local.sh
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

cat >"$TMP/simslim" <<'SH'
#!/usr/bin/env bash
exec "${FAKE_SIMSLIM:?simslim is not stubbed in this test}" "$@"
SH
# The xcrun/simctl/xcodebuild guard shims, next to sim-lease as in the package's bin.
{
  printf '#!/usr/bin/env bash\n# sim-lease-guard: shim for xcrun and simctl\nJQ=jq\n'
  cat "$ROOT/pkgs/sim-lease-protected.sh" "$ROOT/pkgs/sim-lease-guard.sh"
} >"$TMP/sim-lease-guard"
ln -s sim-lease-guard "$TMP/xcrun"
ln -s sim-lease-guard "$TMP/simctl"
ln -s sim-lease-guard "$TMP/xcodebuild"
{
  printf '#!/usr/bin/env bash\nset -o errexit -o nounset -o pipefail\n'
  printf 'SIMSLIM=%q\nreadonly SIMSLIM\n' "$TMP/simslim"
  printf 'GUARD_DIR=%q\n' "$TMP"
  cat "$ROOT/pkgs/sim-lease-protected.sh" "$ROOT/pkgs/sim-lease.sh"
} >"$TMP/sim-lease"
chmod +x "$TMP/simslim" "$TMP/sim-lease" "$TMP/sim-lease-guard"

if command -v shellcheck >/dev/null; then
  shellcheck "$TMP/sim-lease" "$TMP/sim-lease-guard" "$ROOT"/tests/sim-lease-*.sh
  echo 'shellcheck: PASS'
else
  echo 'shellcheck: not installed, skipped'
fi

# leftovers DIR: the PIDs of processes still running from a test run whose
# TMPDIR was DIR (on Linux by their environment, else by their command line).
leftovers() {
  if [[ -d /proc/self ]]; then
    grep -lsxzF "TMPDIR=$1" /proc/[0-9]*/environ | cut -d/ -f3 || true
  else
    pgrep -f -- "$1" || true
  fi
}

# Each test runs with its own TMPDIR, and must leave no process behind: a
# background helper it started and did not stop would run on after it.
for test in protected devices recovery guard protected-set; do
  mkdir -p "$TMP/runs/$test"
  run_tmp=$(cd "$TMP/runs/$test" && pwd -P)
  TMPDIR=$run_tmp bash "$ROOT/tests/sim-lease-$test.sh" "$TMP/sim-lease"
  for _ in $(seq 50); do
    left=$(leftovers "$run_tmp")
    [[ -n $left ]] || break
    sleep 0.1
  done
  if [[ -n $left ]]; then
    echo "sim-lease-$test.sh left processes running:" >&2
    # shellcheck disable=SC2086
    ps -o pid=,args= -p $left >&2 || true
    # shellcheck disable=SC2086
    kill $left 2>/dev/null || true
    exit 1
  fi
done
