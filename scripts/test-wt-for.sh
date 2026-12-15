#!/usr/bin/env bash
# End-to-end test for wt-for.sh against a throwaway git repo, with private WT_FOR_ROOT / WT_FOR_STATE_DIR / port range.
# Never touches the user's worktrees, registry or scratch dirs.
# Usage: scripts/test-wt-for.sh
# shellcheck disable=SC2016,SC2034  # expect() evals its single-quoted checks later
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT=$HERE/wt-for.sh
ROOT=$(mktemp -d /private/tmp/wt-for-test.XXXXXX)
REPO=$ROOT/repo
WT_ROOT=$ROOT/wt
export WT_FOR_ROOT=$WT_ROOT WT_FOR_STATE_DIR=$ROOT/state WT_FOR_PORT_RANGE=39700-39799
REGISTRY=$WT_FOR_STATE_DIR/ports.tsv
HTTP_PID=""

cleanup() {
  [ -n "$HTTP_PID" ] && kill "$HTTP_PID" 2>/dev/null || true
  if [ -n "${WT_FOR_TEST_KEEP:-}" ]; then echo "kept $ROOT"; else rm -rf "$ROOT"; fi
}
trap cleanup EXIT

# Throwaway remote + clone so origin/HEAD resolves as it does in a real repo.
git init -q --bare "$ROOT/origin.git"
git -c init.defaultBranch=master init -q "$REPO"
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name Test
printf '{"name":"wt-for-test"}\n' > "$REPO/package.json"
git -C "$REPO" add package.json
git -C "$REPO" commit -q -m init
git -C "$REPO" remote add origin "$ROOT/origin.git"
git -C "$REPO" push -q -u origin master
git -C "$REPO" remote set-head origin -a >/dev/null 2>&1

pass=0 fail=0
expect() {
  if eval "$2"; then echo "  PASS  $1"; pass=$((pass + 1)); else echo "  FAIL  $1"; fail=$((fail + 1)); fi
}
ports_of() { printf '%s\n' "$1" | sed -n 's/^Ports: \([0-9][0-9]*-[0-9][0-9]*\) .*/\1/p'; }
registry_has() { [ -f "$REGISTRY" ] && grep -q "$(printf '\t%s\t' "$1")" "$REGISTRY"; }

echo "=== two builders get disjoint worktrees, scratch dirs and port blocks ==="
out_a=$("$SCRIPT" "$REPO" builder-a --ports 3)
out_b=$("$SCRIPT" "$REPO" builder-b --ports 3)
ports_a=$(ports_of "$out_a")
ports_b=$(ports_of "$out_b")
expect "builder-a gets 39700-39702" '[ "$ports_a" = 39700-39702 ]'
expect "builder-b gets the next block 39703-39705" '[ "$ports_b" = 39703-39705 ]'
expect "blocks are disjoint" '[ "$ports_a" != "$ports_b" ]'
expect "builder-a worktree exists on branch builder-a" '[ -e "$WT_ROOT/repo-builder-a/.git" ] && [ "$(git -C "$WT_ROOT/repo-builder-a" branch --show-current)" = builder-a ]'
expect "builder-b worktree exists on branch builder-b" '[ -e "$WT_ROOT/repo-builder-b/.git" ] && [ "$(git -C "$WT_ROOT/repo-builder-b" branch --show-current)" = builder-b ]'
expect "scratch and pids dirs exist for both" '[ -d "$WT_ROOT/.scratch/builder-a/pids" ] && [ -d "$WT_ROOT/.scratch/builder-b/pids" ]'
expect "prints the package.json hint before the block" '[[ $out_a == *"install with your repo"*"filtered install"* ]]'
expected_block=$(printf 'Worktree: %s\nBranch: builder-a\nPorts: 39700-39702 (yours only)\nScratch: %s (yours only; never write to shared /tmp names)\nStop your servers by the pids in %s/pids or by your ports; never pkill -f a pattern.' "$WT_ROOT/repo-builder-a" "$WT_ROOT/.scratch/builder-a" "$WT_ROOT/.scratch/builder-a")
expect "last five lines are exactly the paste block" '[ "$(printf "%s\n" "$out_a" | tail -n 5)" = "$expected_block" ]'

echo "=== an occupied port is skipped ==="
python3 -m http.server 39706 --bind 127.0.0.1 >/dev/null 2>&1 &
HTTP_PID=$!
for _ in $(seq 30); do lsof -nP -iTCP:39706 -sTCP:LISTEN >/dev/null 2>&1 && break; sleep 0.1; done
out_c=$("$SCRIPT" "$REPO" builder-c --ports 3)
ports_c=$(ports_of "$out_c")
expect "builder-c skips listener on 39706 and gets 39707-39709" '[ "$ports_c" = 39707-39709 ]'
kill "$HTTP_PID" 2>/dev/null || true
wait "$HTTP_PID" 2>/dev/null || true
HTTP_PID=""

echo "=== a clean existing worktree is reused ==="
out_a2=$("$SCRIPT" "$REPO" builder-a --ports 3)
expect "same ports block returned" '[ "$(ports_of "$out_a2")" = 39700-39702 ]'
expect "same worktree returned" '[[ $out_a2 == *"Worktree: $WT_ROOT/repo-builder-a"* ]]'
expect "registry has no duplicate builder-a entry" '[ "$(grep -c "$(printf "\tbuilder-a\t")" "$REGISTRY")" = 1 ]'

echo "=== a dirty worktree is refused ==="
echo scratch > "$WT_ROOT/repo-builder-a/untracked.txt"
status=0
out_dirty=$("$SCRIPT" "$REPO" builder-a --ports 3 2>&1) || status=$?
expect "exits nonzero" '[ "$status" != 0 ]'
expect "says the worktree is dirty" '[[ $out_dirty == *"dirty"* ]]'
expect "does not print a paste block" '[[ $out_dirty != *"Worktree:"* ]]'
rm -f "$WT_ROOT/repo-builder-a/untracked.txt"

echo "=== --release frees the ports entry and removes scratch, keeping the worktree ==="
"$SCRIPT" --release builder-b >/dev/null 2>&1
expect "registry no longer lists builder-b" '! registry_has builder-b'
expect "scratch dir removed" '[ ! -e "$WT_ROOT/.scratch/builder-b" ]'
expect "worktree kept" '[ -e "$WT_ROOT/repo-builder-b/.git" ]'
out_d=$("$SCRIPT" "$REPO" builder-d --ports 3)
expect "next builder reuses the freed block 39703-39705" '[ "$(ports_of "$out_d")" = 39703-39705 ]'

echo "=== an entry whose worktree was deleted is reclaimed ==="
rm -rf "$WT_ROOT/repo-builder-a"
out_e=$("$SCRIPT" "$REPO" builder-e --ports 3)
expect "next builder reuses the stale block 39700-39702" '[ "$(ports_of "$out_e")" = 39700-39702 ]'
expect "registry no longer lists builder-a" '! registry_has builder-a'

echo
echo "passed: $pass  failed: $fail"
[ "$fail" = 0 ]
