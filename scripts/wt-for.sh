#!/usr/bin/env bash
# Give one builder its own git worktree, port block and scratch dir so parallel builders never share any of them.
# Usage:
#   wt-for.sh <repo-path> <builder-name> [--base <ref>] [--ports N]
#   wt-for.sh --release <builder-name>
# State lives in WT_FOR_STATE_DIR (default ~/.local/state/wt-for); worktrees and scratch live in WT_FOR_ROOT (default ~/wt).
set -euo pipefail

ROOT=${WT_FOR_ROOT:-"$HOME/wt"}
STATE_DIR=${WT_FOR_STATE_DIR:-"$HOME/.local/state/wt-for"}
REGISTRY=$STATE_DIR/ports.tsv
LOCK=$STATE_DIR/ports.lock
PORT_RANGE=${WT_FOR_PORT_RANGE:-3100-3999}

die() { echo "wt-for: $*" >&2; exit 1; }

usage() {
  cat >&2 <<'EOF'
Usage: wt-for.sh <repo-path> <builder-name> [--base <ref>] [--ports N]
       wt-for.sh --release <builder-name>
Env: WT_FOR_ROOT (default ~/wt), WT_FOR_STATE_DIR (default ~/.local/state/wt-for),
     WT_FOR_PORT_RANGE (default 3100-3999)
EOF
}

is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }

validate_builder() {
  case "$1" in
    ''|*/*|*' '*|*[!A-Za-z0-9._-]*) die "invalid builder name '$1' (use letters, digits, . _ -)" ;;
  esac
  case "$1" in
    [A-Za-z0-9]*) ;;
    *) die "invalid builder name '$1' (must start with a letter or digit)" ;;
  esac
}

LOCK_HELD=0
LIVE_FILE=""
cleanup() {
  [ -n "$LIVE_FILE" ] && rm -f "$LIVE_FILE"
  if [ "$LOCK_HELD" = 1 ]; then rm -rf "$LOCK"; LOCK_HELD=0; fi
}
trap cleanup EXIT

acquire_lock() {
  mkdir -p "$STATE_DIR"
  local tries=0 lp
  while ! mkdir "$LOCK" 2>/dev/null; do
    if [ -f "$LOCK/pid" ]; then
      lp=$(cat "$LOCK/pid" 2>/dev/null || true)
      if [ -n "$lp" ] && ! kill -0 "$lp" 2>/dev/null; then
        rm -rf "$LOCK"
        continue
      fi
    fi
    tries=$((tries + 1))
    [ "$tries" -ge 300 ] && die "timed out waiting for registry lock $LOCK"
    sleep 0.1
  done
  echo $$ > "$LOCK/pid"
  LOCK_HELD=1
}

# Copy live entries (worktree still exists) to $LIVE_FILE and reclaim the rest from the registry.
filter_live() {
  LIVE_FILE="$STATE_DIR/live.$$"
  : > "$LIVE_FILE"
  if [ -f "$REGISTRY" ]; then
    local ps n b w c p
    while IFS=$'\t' read -r ps n b w c p || [ -n "$ps" ]; do
      [ -n "$ps" ] || continue
      [ -d "$w" ] || continue
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ps" "$n" "$b" "$w" "$c" "$p" >> "$LIVE_FILE"
    done < "$REGISTRY"
  fi
}

# Replace the registry with $LIVE_FILE minus builder's old entry, plus new_line if non-empty.
save_registry() { # builder new_line
  local builder=$1 new_line=$2 tmp="$STATE_DIR/ports.tsv.tmp.$$"
  : > "$tmp"
  local ps n b w c p
  while IFS=$'\t' read -r ps n b w c p || [ -n "$ps" ]; do
    [ -n "$ps" ] || continue
    [ "$b" = "$builder" ] && continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ps" "$n" "$b" "$w" "$c" "$p" >> "$tmp"
  done < "$LIVE_FILE"
  [ -n "$new_line" ] && printf '%s\n' "$new_line" >> "$tmp"
  mv "$tmp" "$REGISTRY"
}

LSOF=$(command -v lsof 2>/dev/null || true)
[ -n "$LSOF" ] || [ ! -x /usr/sbin/lsof ] || LSOF=/usr/sbin/lsof
port_in_use() {
  [ -n "$LSOF" ] || return 1
  "$LSOF" -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1
}

# True if [start, start+n-1] overlaps any live entry other than the named builder.
block_taken() { # start n builder
  local start=$1 n=$2 builder=$3 end ps on b w c p oend
  end=$((start + n - 1))
  while IFS=$'\t' read -r ps on b w c p || [ -n "$ps" ]; do
    [ -n "$ps" ] || continue
    [ "$b" = "$builder" ] && continue
    oend=$((ps + on - 1))
    if [ "$start" -le "$oend" ] && [ "$ps" -le "$end" ]; then
      return 0
    fi
  done < "$LIVE_FILE"
  return 1
}

# All ports in [start, start+n-1] must be free of listeners.
block_ports_busy() { # start n
  local p=$1 end
  end=$((p + $2 - 1))
  while [ "$p" -le "$end" ]; do
    port_in_use "$p" && return 0
    p=$((p + 1))
  done
  return 1
}

do_release() {
  local builder=$1
  validate_builder "$builder"
  acquire_lock
  filter_live
  save_registry "$builder" ""
  rm -rf "$ROOT/.scratch/$builder"
  echo "wt-for: released $builder (ports freed, scratch removed; worktree kept)" >&2
}

main() {
  if [ "${1:-}" = "--release" ]; then
    [ $# -eq 2 ] || { usage; exit 2; }
    do_release "$2"
    return 0
  fi
  if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then usage; exit 0; fi
  [ $# -ge 2 ] || { usage; exit 2; }

  local repo=$1 builder=$2
  shift 2
  local base="" nports=10
  while [ $# -gt 0 ]; do
    case "$1" in
      --base) [ $# -ge 2 ] || die "--base needs a ref"; base=$2; shift 2 ;;
      --ports) [ $# -ge 2 ] || die "--ports needs a number"; nports=$2; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) die "unknown argument: $1" ;;
    esac
  done

  validate_builder "$builder"
  is_uint "$nports" && [ "$nports" -gt 0 ] || die "--ports must be a positive number"

  case "$PORT_RANGE" in
    *-*) RANGE_START=${PORT_RANGE%-*}; RANGE_END=${PORT_RANGE#*-} ;;
    *) die "WT_FOR_PORT_RANGE must be start-end (got '$PORT_RANGE')" ;;
  esac
  if ! is_uint "$RANGE_START" || ! is_uint "$RANGE_END"; then
    die "WT_FOR_PORT_RANGE must be start-end (got '$PORT_RANGE')"
  fi
  [ "$RANGE_START" -le "$RANGE_END" ] || die "WT_FOR_PORT_RANGE start must be <= end"
  [ $((RANGE_END - RANGE_START + 1)) -ge "$nports" ] || die "port range $PORT_RANGE is smaller than --ports $nports"

  [ -d "$repo" ] || die "repo not found: $repo"
  repo=$(cd "$repo" && pwd)
  git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository: $repo"

  local repo_base wt_path branch
  repo_base=$(basename "$repo")
  wt_path="$ROOT/$repo_base-$builder"

  if [ -e "$wt_path" ]; then
    if [ ! -e "$wt_path/.git" ]; then
      die "$wt_path exists but is not a git worktree; move it aside or use another builder name"
    fi
    if [ -n "$(git -C "$wt_path" status --porcelain 2>/dev/null || true)" ]; then
      die "worktree $wt_path is dirty; commit, stash or remove its changes before reusing it"
    fi
    branch=$(git -C "$wt_path" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
    [ -n "$branch" ] || die "worktree $wt_path is not on a branch (detached HEAD); check it out or remove it"
    echo "wt-for: reusing clean worktree $wt_path" >&2
  else
    git -C "$repo" remote get-url origin >/dev/null 2>&1 || [ -n "$base" ] || die "no origin remote in $repo to fetch from; pass --base <ref>"
    if [ -z "$base" ]; then
      git -C "$repo" fetch -q || die "git fetch failed in $repo"
      base=$(git -C "$repo" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
      [ -n "$base" ] || die "cannot resolve origin/HEAD in $repo; pass --base <ref>"
    elif git -C "$repo" remote get-url origin >/dev/null 2>&1; then
      git -C "$repo" fetch -q || die "git fetch failed in $repo"
    fi
    mkdir -p "$ROOT"
    HUSKY=0 git -C "$repo" worktree add -q -b "$builder" "$wt_path" "$base" \
      || die "git worktree add failed for $wt_path (branch '$builder' may already exist elsewhere)"
    branch=$builder
  fi

  local scratch="$ROOT/.scratch/$builder"
  mkdir -p "$scratch/pids"

  local port_start="" old_start="" old_n="" existing_line="" ps n b w c p
  acquire_lock
  filter_live

  # Reuse this builder's existing allocation if it points at this worktree.
  while IFS=$'\t' read -r ps n b w c p || [ -n "$ps" ]; do
    [ -n "$ps" ] || continue
    if [ "$b" = "$builder" ] && [ "$w" = "$wt_path" ]; then
      existing_line=$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$ps" "$n" "$b" "$w" "$c" "$p")
      old_start=$ps
      old_n=$n
      break
    fi
  done < "$LIVE_FILE"

  if [ -n "$existing_line" ]; then
    port_start=$old_start
    nports=$old_n
  else
    local cand=$RANGE_START last=$((RANGE_END - nports + 1))
    while [ "$cand" -le "$last" ]; do
      if ! block_taken "$cand" "$nports" "$builder" && ! block_ports_busy "$cand" "$nports"; then
        port_start=$cand
        break
      fi
      cand=$((cand + 1))
    done
    [ -n "$port_start" ] || die "no free block of $nports ports in $PORT_RANGE"
    existing_line=$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$port_start" "$nports" "$builder" "$wt_path" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$$")
  fi
  save_registry "$builder" "$existing_line"
  rm -f "$LIVE_FILE"
  LIVE_FILE=""

  if [ -f "$wt_path/package.json" ]; then
    echo "wt-for: package.json found: install with your repo's filtered install before building"
  fi

  local port_end=$((port_start + nports - 1))
  printf 'Worktree: %s\n' "$wt_path"
  printf 'Branch: %s\n' "$branch"
  printf 'Ports: %s-%s (yours only)\n' "$port_start" "$port_end"
  printf 'Scratch: %s (yours only; never write to shared /tmp names)\n' "$scratch"
  printf 'Stop your servers by the pids in %s/pids or by your ports; never pkill -f a pattern.\n' "$scratch"
}

main "$@"
