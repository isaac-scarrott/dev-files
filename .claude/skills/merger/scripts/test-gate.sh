#!/usr/bin/env bash
# test-gate.sh: fixture tests for gate_eval and the landing decision rules in _gate.sh against
# gate-checks.conf. Feeds canned `gh pr checks --json`-shaped JSON and changed-file lists.
# Bash 3.2 compatible.
set -u
S=$(cd "$(dirname "$0")" && pwd); . "$S/_gate.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/merger-gate-test.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
fails=0

# fixture <name> <checks-json> <changed-files>
fixture() {
  printf '%s\n' "$2" > "$T/$1.json"
  printf '%s\n' "$3" > "$T/$1.files"
}

assert() { # assert <fixture> <land|hold> <expected substring or ->
  local name=$1 want=$2 needle=$3 out rc
  out=$(gate_eval "$T/$name.json" "$T/$name.files"); rc=$?
  local got=hold
  [ $rc -eq 0 ] && got=land
  local ok=1
  [ "$got" = "$want" ] || ok=0
  if [ "$needle" != "-" ]; then
    printf '%s' "$out" | grep -q -- "$needle" || ok=0
  fi
  if [ $ok = 1 ]; then
    printf 'PASS gate       %-22s %-4s  %s\n' "$name" "$got" "$out"
  else
    printf 'FAIL gate       %-22s want %s got %s  %s\n' "$name" "$want" "$got" "$out"
    fails=$((fails + 1))
  fi
}

assert_action() { # assert_action <land|watchqueue> <fixture> <expected>
  local kind=$1 name=$2 want=$3 out got ok=1
  out=$(gate_eval "$T/$name.json" "$T/$name.files")
  if [ "$kind" = land ]; then got=$(gate_land_action "$out"); else got=$(gate_watchqueue_action "$out"); fi
  [ "$got" = "$want" ] || ok=0
  if [ $ok = 1 ]; then
    printf 'PASS %-10s %-22s %s\n' "$kind" "$name" "$got"
  else
    printf 'FAIL %-10s %-22s want %s got %s  (%s)\n' "$kind" "$name" "$want" "$got" "$out"
    fails=$((fails + 1))
  fi
}

pass() { printf '{"name":"%s","state":"SUCCESS","bucket":"pass","link":"https://example/%s"}' "$1" "$1"; }
pending() { printf '{"name":"%s","state":"PENDING","bucket":"pending","link":"https://example/%s"}' "$1" "$1"; }
failck() { printf '{"name":"%s","state":"FAILURE","bucket":"fail","link":"https://example/%s"}' "$1" "$1"; }
cancel() { printf '{"name":"%s","state":"CANCELLED","bucket":"cancel","link":"https://example/%s"}' "$1" "$1"; }

fixture all-pass "[$(pass ci),$(pass lint),$(pass test)]" "src/index.ts"
fixture red-non-required "[$(pass ci),$(pass lint),$(failck contrast)]" "src/index.ts"
fixture one-pending "[$(pass ci),$(pending visual),$(pass lint)]" "src/index.ts"
fixture one-cancelled "[$(pass ci),$(cancel behaviour)]" "src/index.ts"
fixture sdk-missing-gates "[$(pass ci),$(pass lint)]" "apps/storefront-sdk/src/card.tsx"
fixture sdk-gates-green "[$(pass ci),$(pass storefront-sdk-gates)]" "apps/storefront-sdk/src/card.tsx"
fixture non-sdk "[$(pass ci),$(pass lint)]" "apps/web/src/page.tsx"
fixture empty-checks "[]" "src/index.ts"
fixture sdk-gates-red "[$(pass ci),$(failck storefront-sdk-gates)]" "apps/storefront-sdk/src/card.tsx"
fixture fail-and-pending "[$(failck contrast),$(pending ci)]" "src/index.ts"

# 1. gate_eval verdicts
assert all-pass land LAND
assert red-non-required hold "fail: contrast"
assert one-pending hold "pending: visual"
assert one-cancelled hold "cancel: behaviour"
assert sdk-missing-gates hold "missing: storefront-sdk-gates"
assert sdk-gates-green land LAND
assert non-sdk land LAND
assert empty-checks hold "pending: no checks reported"
assert sdk-gates-red hold "fail: storefront-sdk-gates"

# 2. ignore directive: only in a temp conf; gate-checks.conf stays clean
cat "$GATE_CONF" > "$T/gate-ignore.conf"
printf 'ignore contrast\n' >> "$T/gate-ignore.conf"
out=$(GATE_CONF="$T/gate-ignore.conf" bash -c '. "$1"; gate_eval "$2" "$3"' _ "$S/_gate.sh" "$T/red-non-required.json" "$T/red-non-required.files"); rc=$?
if [ $rc -eq 0 ] && [ "$out" = LAND ]; then
  printf 'PASS gate       %-22s land  %s\n' red-ignored "$out"
else
  printf 'FAIL gate       %-22s want land got %s  %s\n' red-ignored "$rc" "$out"
  fails=$((fails + 1))
fi

# 3. land.sh decision: wait on pending/missing, alarm on terminal red/cancel, queue on LAND
assert_action land all-pass queue
assert_action land red-non-required alarm
assert_action land one-pending wait
assert_action land one-cancelled alarm
assert_action land sdk-missing-gates wait
assert_action land sdk-gates-green queue
assert_action land non-sdk queue
assert_action land empty-checks wait
assert_action land sdk-gates-red alarm
assert_action land fail-and-pending wait

# 4. watch-queue.sh precheck: stop only on red/cancel, never on pending/missing
assert_action watchqueue all-pass continue
assert_action watchqueue red-non-required stop
assert_action watchqueue one-pending continue
assert_action watchqueue one-cancelled stop
assert_action watchqueue sdk-missing-gates continue
assert_action watchqueue sdk-gates-green continue
assert_action watchqueue non-sdk continue
assert_action watchqueue empty-checks continue
assert_action watchqueue sdk-gates-red stop
assert_action watchqueue fail-and-pending stop

if [ $fails -eq 0 ]; then
  echo "ALL PASS"
  exit 0
fi
echo "$fails test(s) failed"
exit 1
