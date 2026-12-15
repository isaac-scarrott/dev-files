#!/usr/bin/env bash
# test-gate.sh: fixture tests for gate_eval in _gate.sh against gate-checks.conf.
# Feeds canned `gh pr checks --json`-shaped JSON and changed-file lists. Bash 3.2 compatible.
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
    printf 'PASS %-22s %-4s  %s\n' "$name" "$got" "$out"
  else
    printf 'FAIL %-22s want %s got %s  %s\n' "$name" "$want" "$got" "$out"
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

assert all-pass land LAND
assert red-non-required hold "fail: contrast"
assert one-pending hold "pending: visual"
assert one-cancelled hold "cancel: behaviour"
assert sdk-missing-gates hold "missing: storefront-sdk-gates"
assert sdk-gates-green land LAND
assert non-sdk land LAND
assert empty-checks hold "pending: no checks reported"
assert sdk-gates-red hold "fail: storefront-sdk-gates"

if [ $fails -eq 0 ]; then
  echo "ALL PASS (9 fixtures)"
  exit 0
fi
echo "$fails fixture(s) failed"
exit 1
