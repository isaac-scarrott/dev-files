# AGENTS.md

Project-specific context for the dev-files repo. Personal/global rules already live in `~/.claude/CLAUDE.md`; this file should not repeat them.

See `README.md` for the user-facing overview.

## What this is

A dotfiles repo where the repo is source of truth. Configs at their normal paths (`~/.zshrc`, `~/.config/nvim`, `~/.claude/settings.json`, IDE settings under `~/Library/Application Support/...`) are symlinks pointing into this repo. Editing a config in its usual place edits the repo.

macOS only. `install.sh` hardcodes Library paths.

## Where things live

- `install.sh` — bootstrap. The `LINKS` array in `install.sh` is the source of truth for what gets symlinked from `~/` into this repo. Skills under `.claude/skills/*/SKILL.md` are added automatically for all four tools, and external skills are listed once in `EXTERNAL_SKILLS`; any other new tracked file goes in `LINKS`.
- `vendor.manifest` — declarative list of upstream files fetched by `scripts/vendor.sh`. Format: `OWNER/REPO REF SRC_PATH DEST_PATH` per line.
- `.githooks/pre-commit` — re-runs `vendor.sh` and re-stages destinations when `vendor.manifest` is in the commit.
- `scripts/drift.sh` — read-only by default; `--fix` re-vendors, bumps submodules, re-links and prunes stale links. Refuses on a dirty tree.
- `scripts/test-install.sh` — sandboxed bash tests for `install.sh` against a `mktemp -d` HOME. ~1s.
- `scripts/opencode-safe-restart.sh` — the way to restart the shared OpenCode service: shows what it interrupts, waits for
  quiet, wakes stranded sessions. `scripts/test-opencode-safe-restart.sh` runs it against a private service (~3 min).
- `.claude/marketplaces/dev-files/plugins/orchestration-view` — a mod (Claude Code function hooks): the pane over the
  orchestrator/merger ledger. Enabled through `enabledPlugins` in `.claude/settings.json`, loaded from this directory, so
  there is nothing to symlink. Run `claude plugin validate` and `claude plugin test` on its folder before committing.
- `apps/notch-usage/` — Swift notch app showing 5h/week(/month) usage for each cliproxy Claude account, the Codex
  ChatGPT login (`~/.codex/auth.json` → `chatgpt.com/backend-api/wham/usage`), Antigravity's model groups (`agy usage
  --json`) and every OpenCode Go key, shown as one pool (OpenCode's own credential store). One file per provider under `Providers/`; every
  surface reads one `NotchSnapshot` (`Presentation.swift`). Its own `install.sh` (called from the
  root one) builds it and renders a LaunchAgent with the absolute binary path. Anthropic's `/api/oauth/usage`
  rate-limits hard, so keep its 5-minute poll floor and backoff; check layout with `--worst-case`.
- `mcp.manifest.json` — canonical MCP server list. `scripts/gen-mcp.sh` renders it per tool: Claude plugin `.mcp.json` files, OpenCode's `opencode.json` `.mcp` key, and Codex's `~/.codex/config.toml`. The `targets` array on each server picks which tools get it; a target named in `opencodeProjects` writes `<dir>/.opencode/opencode.json` (git-excluded) for each listed dir, so a server loads only in sessions under it (OpenCode reads that file from every parent directory). The merged targets (OpenCode, Codex, Antigravity) only own names in the manifest, so removing a server means moving its name to `retired`; the script then deletes it everywhere.

## Three agent harnesses, one source

Claude Code, OpenCode, and Codex (CLI / IDE extension / desktop app — they share `~/.codex/`) all read the same canonical files, never copies:

- **Instructions**: `global/AGENTS.md` symlinks to `~/.claude/CLAUDE.md`, `~/.config/opencode/AGENTS.md`, and `~/.codex/AGENTS.md`.
- **Skills**: `.claude/skills/*` symlink into each tool's skills dir automatically, for Claude, OpenCode, Codex and Antigravity. The `SKILL.md` frontmatter format is identical across all of them, except that Codex ignores `disable-model-invocation`: a manual-only skill also needs `agents/openai.yaml` (see `merger`).
- **MCP**: rendered from `mcp.manifest.json` (above), not symlinked.

Codex's `~/.codex/config.toml` is **never symlinked** — Codex owns and rewrites it (hook/marketplace state) and it holds secrets. `gen-mcp.sh` only maintains a marked `# >>> dev-files managed MCP` block inside it; everything else is left alone. Don't hand-add an `[mcp_servers.NAME]` to `config.toml` for a name already in the manifest — TOML rejects duplicate tables.

## Rules for changes in this repo

- **Adding a tracked file**: append to `LINKS` in `install.sh`, then run `./install.sh`. Don't `ln -s` by hand. A new skill needs no edit: add `.claude/skills/<name>/SKILL.md` and `install.sh` links it for all four tools; an external skill is one line in `EXTERNAL_SKILLS`.
- **Linking something from a sibling repo**: give `LINKS` an absolute src instead of a repo-relative one. Those links are best-effort — `install.sh` warns and moves on when the repo isn't cloned, and `drift.sh` stays quiet rather than calling it drift.
- **Adding an upstream file**: add a line to `vendor.manifest` and stage it. The pre-commit hook handles the fetch and re-stage. Prefer a commit SHA over `main` when pinning matters.
- **Adding a submodule**: avoid unless the upstream is a whole repo we want as-is. For individual files, use `vendor.manifest`.
- **Touching `install.sh` or anything under `scripts/`**: run `./scripts/test-install.sh` before committing.
- **After pulling upstream changes**: `./scripts/drift.sh` to inspect, `--fix` to apply.

## Vendored content

`.claude/skills/{grilling,writing-for-agents}/`, plus `write-in-my-voice/HUMANIZER.md`, is fetched by `vendor.sh` from upstream repos listed in `vendor.manifest`. Editing those files by hand is pointless because the next vendor run overwrites them. Patch upstream, or change the manifest source.
