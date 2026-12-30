#!/usr/bin/env bash
# Bootstrap dev-files on a macOS machine.
# - Sets git hooksPath
# - Initializes submodules
# - Runs vendor.sh to fetch upstream files
# - Symlinks dev-files content into ~/, ~/.config/, ~/.claude/, Library/Application Support/
# - Builds apps/notch-usage and loads its login LaunchAgent
# Idempotent: safe to re-run; existing files get backed up with timestamped .bak before linking.
#
# Source it (e.g. `source install.sh`) to access LINKS and link_one without running main.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Format: <dest absolute path>|<src path relative to dev-files, or an absolute path
# for a sibling repo — those are skipped when the repo isn't cloned>
LINKS=(
  "$HOME/.tmux.conf|.tmux.conf"
  "$HOME/tmux-profile.json|tmux-profile.json"
  "$HOME/.zshrc|.zshrc"

  "$HOME/.config/aerospace|.config/aerospace"
  "$HOME/.config/ghostty/config|.config/ghostty/config"
  "$HOME/.config/nvim|.config/nvim"
  "$HOME/.config/zed/settings.json|.config/zed/settings.json"
  "$HOME/.config/zed/keymap.json|.config/zed/keymap.json"
  "$HOME/.config/zed/tasks.json|.config/zed/tasks.json"

  "$HOME/.claude/CLAUDE.md|global/AGENTS.md"
  "$HOME/.config/opencode/AGENTS.md|global/AGENTS.md"
  "$HOME/.claude/settings.json|.claude/settings.json"

  # The implement-ticket wrappers exec these; they live in claude-orchestrate.
  "$HOME/.claude/scripts/orchestrate.sh|$HOME/git/claude-orchestrate/orchestrate.sh"
  "$HOME/.claude/scripts/claude_user.sh|$HOME/git/claude-orchestrate/claude_user.sh"
  "$HOME/.claude/scripts/orchestrator-planner-prompt.md|$HOME/git/claude-orchestrate/orchestrator-planner-prompt.md"
  "$HOME/.claude/scripts/orchestrator-worker-prompt.md|$HOME/git/claude-orchestrate/orchestrator-worker-prompt.md"
  "$HOME/.claude/scripts/orchestrator-conflict-resolver-prompt.md|$HOME/git/claude-orchestrate/orchestrator-conflict-resolver-prompt.md"
  "$HOME/.claude/commands/orchestrate.md|$HOME/git/claude-orchestrate/orchestrate.md"
  "$HOME/.claude/scripts/implement-ticket.sh|.claude/scripts/implement-ticket.sh"
  "$HOME/.claude/scripts/implement-ticket-folder.sh|.claude/scripts/implement-ticket-folder.sh"
  "$HOME/.claude/scripts/implementer-prompt.md|.claude/scripts/implementer-prompt.md"
  "$HOME/.claude/scripts/implementer-prompt-folder.md|.claude/scripts/implementer-prompt-folder.md"

  "$HOME/.claude/statusline-command.sh|.claude/statusline-command.sh"

  # OpenCode — same canonical source as Claude (config, skills, agent, commands)
  "$HOME/.config/opencode/opencode.json|.config/opencode/opencode.json"

  # Codex — shares ~/.codex across CLI, IDE extension, and desktop app.
  # Same canonical AGENTS.md and SKILL.md sources as Claude/OpenCode (zero copies).
  # MCP servers are NOT here: they render into ~/.codex/config.toml via scripts/gen-mcp.sh.
  "$HOME/.codex/AGENTS.md|global/AGENTS.md"

  # Antigravity — T3 symlinks ~/.gemini/{AGENTS.md,config/skills,config/mcp_config.json}
  # into each Antigravity profile. MCP servers render into ~/.gemini/config/mcp_config.json via scripts/gen-mcp.sh.
  "$HOME/.gemini/AGENTS.md|global/AGENTS.md"

  "$HOME/.local/bin/claudewho|bin/claudewho"

  "$HOME/Library/Application Support/Code/User/settings.json|ide/vscode/settings.json"
  "$HOME/Library/Application Support/Cursor/User/settings.json|ide/cursor/settings.json"
)

# Skill directories each tool reads; every skill in .claude/skills goes to all four.
SKILL_DIRS=(
  "$HOME/.claude/skills"
  "$HOME/.config/opencode/skills"
  "$HOME/.codex/skills"
  "$HOME/.gemini/config/skills"
)

# Skills kept outside this repo: <name>|<absolute source>|<space-separated tools>
# Tool names: claude, opencode, codex, gemini.
EXTERNAL_SKILLS=(
  "ardia|$HOME/.agents/skills/ardia|codex gemini"
  "cua-driver|$HOME/.agents/skills/cua-driver|codex gemini"
  "reverse-engineer-anything|$HOME/.claude/skills/reverse-engineer-anything|codex opencode gemini"
)

skill_dir() {
  case "$1" in
    claude)   printf '%s\n' "$HOME/.claude/skills" ;;
    opencode) printf '%s\n' "$HOME/.config/opencode/skills" ;;
    codex)    printf '%s\n' "$HOME/.codex/skills" ;;
    gemini)   printf '%s\n' "$HOME/.gemini/config/skills" ;;
  esac
}

# Command directories for Claude and OpenCode; every command in .claude/commands goes to both.
COMMAND_DIRS=(
  "$HOME/.claude/commands"
  "$HOME/.config/opencode/command"
)

for skill_md in "$ROOT"/.claude/skills/*/SKILL.md; do
  [ -f "$skill_md" ] || continue
  skill_name="$(basename "$(dirname "$skill_md")")"
  for skill_target in "${SKILL_DIRS[@]}"; do
    LINKS+=("$skill_target/$skill_name|.claude/skills/$skill_name")
  done
done

for external_entry in "${EXTERNAL_SKILLS[@]}"; do
  IFS='|' read -r external_name external_src external_tools <<< "$external_entry"
  for external_tool in $external_tools; do
    LINKS+=("$(skill_dir "$external_tool")/$external_name|$external_src")
  done
done

for command_md in "$ROOT"/.claude/commands/*.md; do
  [ -f "$command_md" ] || continue
  command_name="$(basename "$command_md")"
  for command_target in "${COMMAND_DIRS[@]}"; do
    LINKS+=("$command_target/$command_name|.claude/commands/$command_name")
  done
done

# Directories whose entries dev-files owns; used to find links whose repo target is gone.
PRUNE_DIRS=("${SKILL_DIRS[@]}" "${COMMAND_DIRS[@]}" "$HOME/.claude/scripts")

# Print managed symlinks whose target is inside this repo and no longer exists.
stale_links() {
  local dir path target
  for dir in "${PRUNE_DIRS[@]}"; do
    [ -d "$dir" ] || continue
    for path in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
      [ -L "$path" ] || continue
      target="$(readlink "$path")"
      case "$target" in
        /*) ;;
        *) target="$dir/$target" ;;
      esac
      case "$target" in
        "$ROOT"/*) ;;
        *) continue ;;
      esac
      [ ! -e "$target" ] || continue
      printf '%s\n' "$path"
    done
  done
}

# Remove stale links reported by stale_links, one line per removal.
prune_stale_links() {
  local path
  while IFS= read -r path; do
    rm "$path"
    echo "  prune:  $path"
  done < <(stale_links)
}

# An absolute src points outside dev-files, at a sibling repo that may not be cloned.
resolve_src() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *)  printf '%s\n' "$ROOT/$1" ;;
  esac
}

link_one() {
  local dest="$1" src="$2"
  local abs_src
  abs_src="$(resolve_src "$src")"
  if [ ! -e "$abs_src" ]; then
    echo "  ! source missing: $src"
    # Only a src inside dev-files is guaranteed present; an external one is best-effort.
    case "$src" in
      /*) return 0 ;;
      *)  return 1 ;;
    esac
  fi
  mkdir -p "$(dirname "$dest")"
  if [ -L "$dest" ]; then
    local current
    current="$(readlink "$dest")"
    if [ "$current" = "$abs_src" ]; then
      echo "  ok:     $dest"
      return 0
    fi
    echo "  relink: $dest (was → $current)"
    rm "$dest"
  elif [ -e "$dest" ]; then
    local bak="$dest.bak.$(date +%s)"
    echo "  backup: $dest → $bak"
    mv "$dest" "$bak"
  fi
  ln -s "$abs_src" "$dest"
  echo "  link:   $dest → $abs_src"
}

link_all() {
  for entry in "${LINKS[@]}"; do
    link_one "${entry%%|*}" "${entry##*|}"
  done
}

main() {
  cd "$ROOT"

  echo "=== git config ==="
  git config core.hooksPath .githooks
  echo "  hooksPath = .githooks"

  echo
  echo "=== submodules ==="
  git submodule update --init --recursive

  echo
  echo "=== vendored files ==="
  scripts/vendor.sh

  echo
  echo "=== symlinks ==="
  link_all

  echo
  echo "=== stale links ==="
  prune_stale_links

  echo
  echo "=== MCP config ==="
  scripts/gen-mcp.sh

  echo
  echo "=== notch-usage ==="
  apps/notch-usage/install.sh

  echo
  echo "done"
}

# Only run main when invoked directly, not when sourced.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main
fi
