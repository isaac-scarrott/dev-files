#!/usr/bin/env bash
# land.sh <pr> [label...]: the one command from "approved" to "deployed". Run it in the background.
#   1. authorise.sh adds the release labels (default "Release Authorised"; pass none with NO_LABEL=1
#      for a Risk: Low PR the merger approves itself) and reruns the label check.
#   2. Waits (up to ~40 min, running unstick.sh each minute) for scripts/gate-checks.conf to pass
#      through gate_pr: every check green and every required-present check present. A terminal
#      red/cancel with nothing pending/missing alarms at once; a timeout alarms. A red label check
#      reports the label it demands. Only LAND proceeds to the queue.
#   3. `gh pr merge --merge` puts it in the queue, or sets auto-merge when checks are still running.
#   4. watch-queue.sh follows it (unstick.sh each loop). watch-deploy.sh follows the deploy.
# Every state change is one line on stdout and in $STATE/land-<pr>.log, and a ledger row update:
#   QUEUED #pr | MERGED #pr <sha> | LANDED #pr run=<id> | ALARM #pr <why>
# ALARM is the only line that needs the merger: a check is not green, the PR left the queue
# unmerged, a label a check demands is missing, or the deploy failed. Nothing here loops `gh pr merge`.
#   LEDGER   path to ledger.py (default ~/.claude/skills/orchestrator/scripts/ledger.py)
set -u
S=$(cd "$(dirname "$0")" && pwd); . "$S/_stack-env.sh"; . "$S/_gate.sh"
P=$1; shift
LOG=$STATE/land-$P.log; LEDGER=${LEDGER:-$HOME/.claude/skills/orchestrator/scripts/ledger.py}
say() { echo "$(date -u +%H:%M) $*" | tee -a "$LOG"; }
ledger() { python3 "$LEDGER" set "$P" "$@" >/dev/null 2>&1 || true; }
alarm() { say "ALARM #$P $*"; ledger holder=merger state=blocked note="land.sh: $*"; exit 1; }
# alarm_not_green <verdict>: keep the label-check hint, then alarm; never returns.
alarm_not_green() {
  local v=$1 lbl
  lbl=$(printf '%s\n' "$v" | sed -n 's/.*fail: \([^;]*\).*/\1/p' | tr ',' '\n' | sed 's/^ *//' | grep -iE 'label|approved' | head -1)
  [ -n "$lbl" ] && alarm "a required label check is still red: $lbl — add the label it names, then rerun land.sh"
  alarm "not green enough to land: $v"
}

# 1. labels
if [ -z "${NO_LABEL:-}" ]; then "$S/authorise.sh" "$P" "$@" | tee -a "$LOG" || alarm "could not add labels"; fi

# 2. wait for the gate; only an explicit `queue` action falls through to the merge below
action=timeout; v="HOLD pending: not checked yet"
for i in $(seq 1 40); do
  "$S/unstick.sh" >/dev/null 2>&1 || true
  v=$(gate_pr "$P")
  action=$(gate_land_action "$v")
  case "$action" in
    queue) break ;;
    alarm) alarm_not_green "$v" ;;
  esac
  echo "$(date -u +%H:%M) waiting #$P: $v" >> "$LOG"
  [ "$i" -lt 40 ] && sleep 60
done
[ "$action" = queue ] || alarm "timed out waiting for checks: $v"

# 3. queue
head=$(gh pr view "$P" --repo "$R" --json headRefOid --jq .headRefOid)
if ! gh pr merge "$P" --repo "$R" --merge 2>>"$LOG"; then
  # already queued / auto-merge already on is not an error; anything else is
  grep -qiE "already|auto-merge" "$LOG" || alarm "gh pr merge refused: $(tail -1 "$LOG")"
fi
say "QUEUED #$P $head"; ledger holder=merger state=queued head="${head:0:10}" note="land.sh watching"

# 4. follow the queue, then the deploy
"$S/watch-queue.sh" "$P" > "$STATE/land-$P.queue" 2>>"$LOG"; rc=$?
out=$(cat "$STATE/land-$P.queue"); say "$out"
case $rc in
  0) sha=${out##* }; ledger state=merged head="${sha:0:10}" note="deploying";
     dep=$("$S/watch-deploy.sh" "$sha" "#$P" 2>>"$LOG"); say "$dep"
     if echo "$dep" | grep -q "conclusion=success"; then say "LANDED #$P ${dep#*run=}"; ledger state=landed note="${dep#*run=}"
     else alarm "deploy did not succeed: $dep"; fi ;;
  1) alarm "closed without merging" ;;
  2) alarm "left the queue unmerged (merge_conflict or failed_checks) — read the group run, fix, then land.sh again" ;;
  3) alarm "a check is red before the queue: ${out#*: }" ;;
  *) alarm "watch-queue.sh exited $rc" ;;
esac
