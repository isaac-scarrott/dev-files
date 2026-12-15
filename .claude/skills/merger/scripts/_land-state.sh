# Sourced by the visual/landing scripts. Landing scratch state lives in a persistent directory,
# not /tmp, so a restart keeps the grid, approved picture set and logs:
#   ${MERGER_STATE_DIR:-$HOME/.local/state/merger}
# The old /tmp/<name> path is kept as a symlink so scripts still reading it keep working.
LAND_STATE=${MERGER_STATE_DIR:-$HOME/.local/state/merger}
mkdir -p "$LAND_STATE"
land_file() { # land_file <basename>: print the persistent path, pointing /tmp/<basename> at it
  local p=$LAND_STATE/$1
  ln -sfn "$p" "/tmp/$1" 2>/dev/null || true
  printf '%s\n' "$p"
}
