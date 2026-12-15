#!/usr/bin/env bash
# stack-land.sh: land the stack recorded in $STATE/stack.txt (owner-approved) after its top PR is green
# under scripts/gate-checks.conf (gate_pr).
# 1. waits until the top PR's checks are green (every check of any kind, required-present checks present),
# 2. stops and prints the failures if not green, 3. authorises every PR, 4. enqueues with
#    `gh stack merge <top>`, falling back to bottom-up prefixes (the whole-stack call can fail once with
#    "could not be completed"), 5. prints when every PR is MERGED. Never force-pushes. Safe to re-run.
set -u
S=$(cd "$(dirname "$0")" && pwd); . "$S/_stack-env.sh"; . "$S/_gate.sh"
LIST=$(awk '{print $1}' "$ST" | tr '\n' ' '); TOP=$(tail -1 "$ST" | awk '{print $1}')
[ -n "$TOP" ] || { echo "Stop: stack is empty"; exit 1; }
echo "Start: stack $LIST top #$TOP"
v="HOLD pending: not checked yet"
for i in $(seq 1 120); do
  v=$(gate_pr "$TOP"); rc=$?
  [ $rc -eq 0 ] && [ "$i" -gt 2 ] && break
  case "$v" in
    *fail:*|*cancel:*) break ;;
  esac
  sleep 45
done
echo "Settled: $v"
if [ "$v" != LAND ]; then
  gh pr view "$TOP" --repo "$R" --json statusCheckRollup --jq '.statusCheckRollup[]|select(.status!="COMPLETED" or .conclusion=="FAILURE" or .conclusion=="CANCELLED")|.name+" "+(.detailsUrl // "")' | head -6
  echo "Stop: not green enough to land on #$TOP ($v), read it"; exit 1
fi
for p in $LIST; do gh pr merge "$p" --disable-auto >/dev/null 2>&1; "$S/authorise.sh" "$p" 2>&1 | tail -1; done
sleep 60
out=$(gh stack merge "$TOP" --merge --yes 2>&1 | tail -2); echo "$out"
case "$out" in *"Added"*) ;; *) echo "Whole-stack call failed, adding prefixes"; for p in $LIST; do gh stack merge "$p" --merge --yes 2>&1 | tail -1; done;; esac
for i in $(seq 1 120); do
  s=$(for p in $LIST; do gh pr view "$p" --json state -q .state; done | sort | uniq -c | tr '\n' ' ' | tr -s ' ')
  case "$s" in *OPEN*) sleep 60;; *) echo "MERGED: stack $LIST ($s)"; exit 0;; esac
done
echo "Stop: not merged after 2h ($s)"
