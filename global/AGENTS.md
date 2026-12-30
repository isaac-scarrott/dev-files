## Code quality

- Always build code cleanly, modularly, and with proper architecture and separation of concerns. Never simply bolt on a feature because I asked for it.
- If you can't find an easy way to build it naturally, and you'd recommend a refactor to make the whole thing clean, stop before starting the work and say so.

## Messages to me

- Start every reply with two or three plain lines on what happened and what you need from me. Put detail after that, and keep it short: I skim long messages.

## Sub-agents

- Implementation goes to DeepSeek, as a defined problem with a defined output. Be strict about scope. In T3 Code that is `delegate_task` with provider `opencode` and model `opencode-go/deepseek-v4.1-flash`.
- If DeepSeek usage is out (usage-limit errors from `opencode-go`), use Anthropic's Haiku (provider `claudeAgent`) for the same work until it resets. Don't wait or ask.
- Ask for proof of work (diff, command + output, screenshot), not a summary. Do a one-step review of the diff before accepting it.
- Anthropic's Opus for design and high-level work, and ideally to prepare DeepSeek (or Haiku fallback) handoffs (specs, UI mocks).
- Claude models (Opus, Haiku, Sonnet, Fable) always run through Anthropic's own Claude provider, never through OpenCode. Use the latest version of each.
- When spawning sub-agents, always pass the model explicitly as above. This counts as my explicit request.

## UI work

- For any UI change, load the `interface-design` skill first, and tell sub-agents to do the same.

## AWS credentials

- If AWS credentials are expired/missing, refresh them yourself with `aws sso login` (e.g. `aws sso login --profile holibob` on Holibob work) — don't stop to ask me.

## Browser

- Use the `browse` MCP (`execute`, `status`, `tabs`) as the default browser automation tool rather than T3's built-in `preview_*` browser (which is disabled).
- Use the `ardia` skill when a task needs the user's own Ardia browser tabs, cookies, or existing logins.
