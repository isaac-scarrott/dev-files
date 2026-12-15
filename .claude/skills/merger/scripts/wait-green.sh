#!/usr/bin/env bash
# wait-green.sh <top-pr>: waits until every stack PR from the bottom up to and including <top-pr>
# is green under scripts/gate-checks.conf (via gate_pr in _gate.sh), running unstick.sh each minute.
# A PR outside the stack is checked alone.
# Exits 0 when green, 2 when a check has failed or been cancelled and none is still pending/missing,
# 1 after ~40 min. Pair with the merge: `wait-green.sh <pr> && gh stack merge <pr> --merge --yes`.
set -u
S=$(cd "$(dirname "$0")" && pwd); . "$S/_stack-env.sh"; . "$S/_gate.sh"
top=$1
prs=$(awk '{print $1}' "$ST" 2>/dev/null); printf '%s\n' $prs | grep -qx "$top" || prs=$top
for i in $(seq 1 40); do
  "$S/unstick.sh" >/dev/null
  bad=""; failed=0; waiting=0
  for p in $prs; do
    v=$(gate_pr "$p")
    if [ "$v" != LAND ]; then
      bad="$bad #$p[$v]"
      case "$(gate_land_action "$v")" in
        alarm) failed=1 ;;
        *) waiting=1 ;;
      esac
    fi
    [ "$p" = "$top" ] && break
  done
  [ -z "$bad" ] && { echo "GREEN through #$top"; exit 0; }
  [ "$failed" = 1 ] && [ "$waiting" = 0 ] && { echo "FAILED:$bad" | cut -c1-400; exit 2; }
  echo "$(date +%H:%M) waiting:$bad" | cut -c1-400
  sleep 60
done
echo "TIMEOUT"; exit 1
