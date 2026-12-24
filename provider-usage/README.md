# Provider Usage

Zeron plugin that recreates the Details Sidebar **Usage** widget in the right panel (`slot:zeron.panel.details`, directly below **Projects worked**).

## Features
- Shows active providers' in-use accounts from Zeron's native usage API (`Claude`, `Codex`, `Cursor`, `Grok`, `Pi`, `Muse`, etc.) plus local collectors via `service.luau` for **Antigravity**, **OpenCode Go**, and **Qwen (Bailian Token Plan)**.
- Automatically omits providers turned off in **Settings → Providers** (`~/.zeron/harness-prefs.json`).
- Collapsed header with color thresholds (`Neutral` >50% or 0%, `Warning` 16–50%, `Danger` 1–15%), reset countdown badge (`≤ 48h` or `0%`), and hover tooltip with absolute reset times.
- Click any row to expand into per-window progress bars (`Success` >25%, `Warning` 11–25%, `Danger` ≤10%) with linear pace markers (`% in deficit` / `% in reserve` and `Lasts until reset` / `Runs out in ...` / `Limit reached`).
- Live updates via Zeron's agent events (`usage.changed`, `usage.reset`, `limit.hit`, `account.switched`, `account.signed_out`, `login.expired`) plus a manual refresh button.
- Per-provider visibility toggles and display options in **Settings → Plugins → Provider Usage**.
