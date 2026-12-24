# Session Recap

Displays a concise 1-2 sentence idle session recap in Zeron's right details panel (`slot:zeron.panel.details`), using the active session's own provider (with optional fallback to another fast local provider).

## Behavior
- Waits until a session has been idle (default `240`s, configurable `[60, 600]`s) with no active stream, compaction, or non-empty composer draft.
- Generates recaps in an isolated empty temp directory with tools and session persistence disabled, so zero extra turns or overhead are added to your live session.
- Persists up to 50 recent recaps keyed by chat ID and message epoch so switching chats does not regenerate unchanged recaps.
- Supports manual on-demand refresh via the refresh button.

## Providers
Each chat uses its own active harness (`antigravity`, `claude-code`, `codex`, `grok`, `qwen`, `opencode`, `pi`, or `cursor`), skipping disabled harnesses from `~/.zeron/harness-prefs.json` and optionally falling back when enabled.
