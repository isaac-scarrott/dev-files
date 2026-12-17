#!/usr/bin/env bash
# Render per-tool MCP config from the canonical manifest (mcp.manifest.json).
#
# Single source of truth: mcp.manifest.json. Outputs:
#   - Claude:      .claude/marketplaces/dev-files/plugins/{personal,holibob}/.mcp.json
#   - OpenCode:    ~/.config/opencode/opencode.json  (.mcp key, merged in place)
#   - Codex:       ~/.codex/config.toml  ([mcp_servers.*], maintained as a marked block)
#   - Antigravity: ~/.gemini/config/mcp_config.json  (.mcpServers key, merged in place)
#
# Re-run after editing mcp.manifest.json. Idempotent. --check reports drift without writing.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="$ROOT/mcp.manifest.json"
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }
[ -f "$MANIFEST" ] || { echo "missing $MANIFEST" >&2; exit 1; }
CHECK=0
case "${1:-}" in
  --check) CHECK=1 ;;
  "") ;;
  *) echo "Usage: $0 [--check]" >&2; exit 2 ;;
esac
drift=0

render() { # <dest> <content>
  local dest="$1" tmp
  tmp="$(mktemp)"
  printf '%s\n' "$2" > "$tmp"
  if [ -f "$dest" ] && cmp -s "$tmp" "$dest"; then
    echo "  ok: $dest"
  elif [ "$CHECK" -eq 1 ]; then
    echo "  DRIFT: $dest"
    drift=1
  else
    mkdir -p "$(dirname "$dest")"
    cat "$tmp" > "$dest" # Write through symlinks and preserve existing file modes.
    echo "  wrote $dest"
  fi
  rm -f "$tmp"
}

# Claude .mcp.json shape: http -> {type:http,url}; stdio -> {type:stdio,command,args,env}
CLAUDE_SHAPE='map_values(
  if .transport == "http" then {type:"http", url:.url}
  else {type:"stdio", command:(.command | sub("^~/"; $home + "/")), args:(.args // []), env:(.env // {})} end)'

# OpenCode mcp shape: http -> remote; stdio -> local (command as array, env -> environment)
# The background service may start outside a login shell; uvx lives in ~/.local/bin.
# Optional opencodeProtocol becomes OpenCode's per-server `protocol` (for servers that only speak 2026-07-28).
OPENCODE_SHAPE='map_values(
  (if .transport == "http" then {type:"remote", url:.url}
   else {type:"local", command:([(.command | sub("^~/"; $home + "/"))] + (.args // [])),
         environment:({PATH:"{env:HOME}/.local/bin:{env:PATH}"} + (.env // {}))} end)
  + (if .opencodeProtocol then {protocol:.opencodeProtocol} else {} end))'

# Codex shape: raw TOML text, one [mcp_servers.NAME] table per server.
# http -> url; stdio -> command/args/env (env rendered as a TOML inline table).
CODEX_TOML='to_entries | map(
  "[mcp_servers." + .key + "]\n" +
  ( .value as $s
    | if $s.transport == "http" then "url = " + ($s.url | @json)
      else "command = " + (($s.command | sub("^~/"; $home + "/")) | @json) + "\nargs = " + (($s.args // []) | @json)
           + ( ($s.env // {}) | to_entries
               | if length > 0
                 then "\nenv = { " + ([.[] | .key + " = " + (.value | @json)] | join(", ")) + " }"
                 else "" end )
      end )
) | join("\n\n")'

# Antigravity mcp_config.json shape: http -> {url}; stdio -> {command,args,env}
ANTIGRAVITY_SHAPE='map_values(
  if .transport == "http" then {url:.url}
  else {command:(.command | sub("^~/"; $home + "/")), args:(.args // [])}
       + (if (.env // {} | length) > 0 then {env:.env} else {} end)
  end)'

# Names this script owns in merged configs: every server, plus retired ones so they get deleted.
owned_names() {
  jq '(.servers | keys) + (.retired // [])' "$MANIFEST"
}

servers_for() { # <target>
  jq --arg t "$1" '.servers | with_entries(select(.value.targets | index($t)))' "$MANIFEST"
}

write_claude() { # <target> <dest>
  local content
  content="$(servers_for "$1" | jq --arg home "$HOME" "$CLAUDE_SHAPE")"
  render "$2" "$content"
}

PLUGINS="$ROOT/.claude/marketplaces/dev-files/plugins"
write_claude "claude-personal" "$PLUGINS/personal/.mcp.json"
write_claude "claude-holibob"  "$PLUGINS/holibob/.mcp.json"

OC="$HOME/.config/opencode/opencode.json"
if [ -f "$OC" ]; then
  mcp="$(servers_for "opencode" | jq --arg home "$HOME" "$OPENCODE_SHAPE")"
  # Own only the manifest's names; servers other installers add stay.
  names="$(owned_names)"
  content="$(jq --argjson mcp "$mcp" --argjson names "$names" '
    def unowned: with_entries(select(.key as $k | $names | index($k) | not));
    if .mcp.servers? then .mcp = (.mcp | unowned) | .mcp.servers = (.mcp.servers | unowned) + $mcp
    else .mcp = ((.mcp // {}) | unowned) + $mcp end
  ' "$OC")"
  render "$OC" "$content"
else
  content="$(servers_for "opencode" | jq --arg home "$HOME" "$OPENCODE_SHAPE | {\"\$schema\":\"https://opencode.ai/config.json\", mcp:.}")"
  render "$OC" "$content"
fi

# Project-scoped OpenCode targets. OpenCode reads <dir>/.opencode/opencode.json in the session's directory and
# every parent, past the git root, so one file per listed dir covers every checkout and worktree beneath it.
while IFS=$'\t' read -r target dir; do
  dir="${dir/#\~/$HOME}"
  [ -d "$dir" ] || { echo "  skip: $dir (missing)"; continue; }
  mcp="$(servers_for "$target" | jq --arg home "$HOME" "$OPENCODE_SHAPE")"
  render "$dir/.opencode/opencode.json" "$(jq -n --argjson mcp "$mcp" '{"$schema":"https://opencode.ai/config.json", mcp:{servers:$mcp}}')"
  common="$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || continue
  exclude="$common/info/exclude"
  if ! grep -qxF '/.opencode/' "$exclude" 2>/dev/null; then
    if [ "$CHECK" -eq 1 ]; then echo "  DRIFT: $exclude lacks /.opencode/"; drift=1
    else mkdir -p "$common/info"; echo '/.opencode/' >> "$exclude"; echo "  wrote $exclude"; fi
  fi
done < <(jq -r '(.opencodeProjects // {}) | to_entries[] | .key as $t | .value[] | [$t, .] | @tsv' "$MANIFEST")

# Codex shares ~/.codex/config.toml across CLI, IDE extension, and desktop app.
# That file is Codex-owned (it rewrites hook/marketplace state) and may hold secrets,
# so we never symlink or replace it — we maintain a marked block and leave the rest alone.
CODEX="$HOME/.codex/config.toml"
CX_START="# >>> dev-files managed MCP — from mcp.manifest.json; edit there + run scripts/gen-mcp.sh >>>"
CX_END="# <<< dev-files managed MCP <<<"
block="$(servers_for "codex" | jq -r --arg home "$HOME" "$CODEX_TOML")"
if [ -f "$CODEX" ]; then
  # Codex may insert its own servers inside our markers. Move those tables outside
  # the managed block rather than deleting them on the next generation.
  names="$(owned_names | jq -r 'join(" ")')"
  retired="$(jq -r '(.retired // []) | join(" ")' "$MANIFEST")"
  # A retired server's tables go wherever they sit (an earlier run may have moved them out of the block).
  body="$(awk -v s="$CX_START" -v e="$CX_END" -v names="$names" -v retired="$retired" '
    BEGIN { split(names, list, " "); for (i in list) managed[list[i]]=1
            split(retired, rlist, " "); for (i in rlist) gone[rlist[i]]=1 }
    $0==s { inblk=1; keep=0; drop=0; next }
    $0==e { inblk=0; drop=0; next }
    /^\[/ { drop=0 }
    /^\[mcp_servers\./ {
      name=$0; sub(/^\[mcp_servers\./, "", name); sub(/[.\]].*$/, "", name)
      drop=(name in gone)
      if (inblk) keep=!(name in managed)
    }
    drop { next }
    !inblk || keep { print }
  ' "$CODEX")"
  content="$(printf '%s\n\n%s\n%s\n%s' "$body" "$CX_START" "$block" "$CX_END")"
  render "$CODEX" "$content"
else
  umask 077
  content="$(printf '%s\n%s\n%s' "$CX_START" "$block" "$CX_END")"
  render "$CODEX" "$content"
fi

# Antigravity reads ~/.gemini/config/mcp_config.json (and T3 symlinks it into each Antigravity profile).
AGY="$HOME/.gemini/config/mcp_config.json"
agy_mcp="$(servers_for "antigravity" | jq --arg home "$HOME" "$ANTIGRAVITY_SHAPE")"
names="$(owned_names)"
if [ -s "$AGY" ] && jq -e 'type == "object"' "$AGY" >/dev/null 2>&1; then
  content="$(jq --argjson mcp "$agy_mcp" --argjson names "$names" '
    def unowned: with_entries(select(.key as $k | $names | index($k) | not));
    .mcpServers = ((.mcpServers // {}) | unowned) + $mcp
  ' "$AGY")"
else
  content="$(jq -n --argjson mcp "$agy_mcp" '{mcpServers: $mcp}')"
fi
render "$AGY" "$content"

exit "$drift"
