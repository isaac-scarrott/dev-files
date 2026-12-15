# Sourced by scripts that gate landing. Reads gate-checks.conf (the one source of truth for
# "green enough to land") and exposes:
#   gate_eval <checks-json-file> <changed-files-file>
#     checks json is `gh pr checks --json name,state,bucket,link` shape; changed files is one path
#     per line. Prints "LAND" and returns 0, or "HOLD <reasons>" and returns 1.
#   gate_pr <pr>
#     fetches those two from gh (needs $R) and runs gate_eval.
#   gate_land_action <verdict>      -> queue | wait | alarm   (land.sh)
#   gate_watchqueue_action <verdict> -> stop | continue       (watch-queue.sh precheck)
# Bash 3.2 compatible.
_gate_dir=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
GATE_CONF=${GATE_CONF:-$_gate_dir/gate-checks.conf}

gate_eval() {
  local checks_file=$1 files_file=$2 mode="" line directive
  local names="" globs="" ignored="" i g
  local name cls fail="" cancel="" pending="" present="" miss=""
  local applies f reqname count

  [ -f "$GATE_CONF" ] || { echo "HOLD fail: missing gate config $GATE_CONF"; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    [ -z "$line" ] && continue
    set -f
    set -- $line
    set +f
    directive=$1; shift
    case "$directive" in
      mode=*) mode=${directive#mode=} ;;
      require)
        [ $# -ge 1 ] || continue
        reqname=$1; shift
        names="$names$reqname"$'\n'
        if [ $# -ge 1 ]; then globs="$globs$1"$'\n'; else globs="$globs"$'\n'; fi
        ;;
      ignore)
        [ $# -ge 1 ] || continue
        ignored="$ignored$1"$'\n'
        ;;
    esac
  done < "$GATE_CONF"
  [ "$mode" = all-checks-must-pass ] || { echo "HOLD fail: gate-checks.conf mode must be all-checks-must-pass (got '${mode:-none}')"; return 1; }
  [ -f "$checks_file" ] || { echo "HOLD fail: checks fixture missing"; return 1; }

  count=$(jq 'length' "$checks_file" 2>/dev/null)
  [ -n "$count" ] || { echo "HOLD fail: checks json unreadable"; return 1; }
  [ "$count" = 0 ] && { echo "HOLD pending: no checks reported"; return 1; }

  while IFS=$'\t' read -r name cls; do
    [ -z "$name" ] && continue
    if [ -n "$ignored" ] && printf '%s' "$ignored" | grep -Fxq -- "$name"; then continue; fi
    present="$present$name"$'\n'
    case "$cls" in
      pass|skipping) ;;
      fail) fail="$fail${fail:+, }$name" ;;
      cancel|cancelled) cancel="$cancel${cancel:+, }$name" ;;
      pending|in_progress|queued|expected|waiting) pending="$pending${pending:+, }$name" ;;
      *) fail="$fail${fail:+, }$name" ;;
    esac
  done <<EOF
$(jq -r '
  def cls:
    (.bucket // "") as $b |
    if $b != "" then $b
    else ((.state // "") | ascii_upcase) as $s |
      if $s == "SUCCESS" then "pass"
      elif $s == "SKIPPED" or $s == "NEUTRAL" then "skipping"
      elif $s == "PENDING" or $s == "IN_PROGRESS" or $s == "QUEUED" or $s == "EXPECTED" or $s == "WAITING" then "pending"
      elif $s == "CANCELLED" or $s == "CANCELED" then "cancel"
      elif $s == "FAILURE" or $s == "ERROR" or $s == "TIMED_OUT" or $s == "ACTION_REQUIRED" then "fail"
      else ($s | ascii_downcase) end
    end;
  .[] | [.name, cls] | @tsv' "$checks_file" 2>/dev/null)
EOF

  i=0
  while IFS= read -r reqname; do
    [ -z "$reqname" ] && { i=$((i + 1)); continue; }
    g=$(printf '%s\n' "$globs" | sed -n "$((i + 1))p")
    applies=1
    if [ -n "$g" ]; then
      applies=0
      if [ -f "$files_file" ]; then
        while IFS= read -r f; do
          [ -z "$f" ] && continue
          case "$f" in
            $g) applies=1; break ;;
          esac
        done < "$files_file"
      fi
    fi
    if [ "$applies" = 1 ] && ! printf '%s' "$present" | grep -Fxq -- "$reqname"; then
      miss="$miss${miss:+, }$reqname"
    fi
    i=$((i + 1))
  done <<EOF
$names
EOF

  local out=""
  [ -n "$fail" ] && out="$out${out:+; }fail: $fail"
  [ -n "$cancel" ] && out="$out${out:+; }cancel: $cancel"
  [ -n "$pending" ] && out="$out${out:+; }pending: $pending"
  [ -n "$miss" ] && out="$out${out:+; }missing: $miss"
  if [ -n "$out" ]; then echo "HOLD $out"; return 1; fi
  echo "LAND"
  return 0
}

gate_pr() {
  local p=$1 d out rc
  d=$(mktemp -d "${TMPDIR:-/tmp}/merger-gate.XXXXXX") || { echo "HOLD fail: mktemp failed"; return 1; }
  gh pr checks "$p" --repo "$R" --json name,state,bucket,link > "$d/checks.json" 2>/dev/null || true
  [ -s "$d/checks.json" ] || echo '[]' > "$d/checks.json"
  gh pr view "$p" --repo "$R" --json files --jq '.files[].path' > "$d/files" 2>/dev/null || : > "$d/files"
  out=$(gate_eval "$d/checks.json" "$d/files"); rc=$?
  rm -rf "$d"
  printf '%s\n' "$out"
  return $rc
}

# gate_land_action <verdict>: land.sh waits on `wait`; `alarm` is a terminal red/cancel with
# nothing still pending or missing; `queue` is green.
gate_land_action() {
  case "$1" in
    LAND) echo queue; return 0 ;;
    HOLD*)
      if printf '%s\n' "$1" | grep -qE 'fail:|cancel:' && ! printf '%s\n' "$1" | grep -qE 'pending:|missing:'; then
        echo alarm
      else
        echo wait
      fi ;;
    *) echo alarm ;;
  esac
}

# gate_watchqueue_action <verdict>: the prequeue precheck stops only on red/cancel; a pending or
# not-yet-reported required check is normal right after a push, so keep watching.
gate_watchqueue_action() {
  case "$1" in
    HOLD*)
      if printf '%s\n' "$1" | grep -qE 'fail:|cancel:'; then echo stop; else echo continue; fi ;;
    LAND) echo continue ;;
    *) echo stop ;;
  esac
}
