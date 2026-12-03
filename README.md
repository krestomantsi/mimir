# mimir

Minimal, GitHub Copilot (and eventually more) coding agent harness written in [Odin](https://odin-lang.org/), using only Odin's `core:` standard library and `vendor:curl` (system `libcurl` for HTTPS/TLS).
This is mostly because I needed a harness that was minimal, with no js dependencies/runtime so i can easily run it on my rasberry-pi.

## Build

```sh
# Linux / macOS
odin build . -out:mimir -o:speed

# Windows (links vendor:curl's bundled static libs; no external libcurl.dll needed)
odin build . -out:mimir.exe -o:speed
```

## Usage

Start an interactive session with `./mimir` (supports Tab autocomplete for `/` commands):

### 1. Authenticate (OAuth Device Flow)

```text
/login
# Or for GitHub Enterprise:
/login --enterprise company.ghe.com
```

This runs the GitHub OAuth device flow, exchanges the GitHub token for a short-lived Copilot API token via `GET https://api.github.com/copilot_internal/v2/token`, and saves credentials to `~/.config/mimir/auth.json` (mode `0600`).

Auth resolution order:
1. `COPILOT_GITHUB_TOKEN` environment variable
2. `~/.config/mimir/auth.json`
3. `~/.pi/agent/auth.json` (fallback if already authenticated with `pi`)

Short-lived Copilot tokens are refreshed automatically when within 5 minutes of expiry.

### 2. Fetch the Model Catalogue

```text
/models
```

Lists picker-enabled models for your subscription along with context limits, tool support, and supported endpoints (`/chat/completions`, `/responses`, `/v1/messages`).

### 3. Configure and Save Settings

In an interactive session, change the active model or thinking mode and persist the current options:

```text
/model gpt-5.3-codex
/think high
/save-settings
```

Settings are saved to `~/.config/mimir/settings.json` and loaded automatically on startup. The file includes the model, thinking level, API mode, system prompt, max turns, timeout, and whether coding tools are enabled. CLI flags still override their corresponding saved values.

Other interactive commands: `/settings`, `/system-prompt`, `/sessions`, `/save [id]`, `/restore [id|#|last]`, `/compact [instructions|on|off]`, `/queue [clear]`, `/clear`, `/help`, `/quit`.

## Benchmark Comparison

Measured on Linux (x86-64) running the same tool-use task across `mimir`, `pi` (v1.6.1), and `opencode` (v1.19.6) using GitHub Copilot's `gemini-4-neon` (median of 3 runs via `/usr/bin/time`):

> **Prompt:** `"Read README.md and count how many '##' headings it contains. Reply with only the integer."`

| Harness | Task Time (median) | Startup (`--help`) | Peak RAM (Max RSS) | Binary / Package Size |
| :--- | ---: | ---: | ---: | ---: |
| **mimir** | **6.51s** | **5.1 ms** | **16.6 MiB** | **984 KiB** (single binary, dynamic `libcurl`) |
| **pi** | 8.54s | 1253.5 ms | 155.3 MiB | 230 MiB (120 MiB Node.js + 110 MiB JS/deps) |
| **opencode** | 12.32s | 757.5 ms | 483.8 MiB | 206 MiB (single bundled binary) |

*Note: Most of the task wall-clock time is server-side LLM inference latency (which varies across runs); `mimir`'s lower total time comes from near-instant startup, lower harness overhead, and a smaller tool/prompt payload.*

## Files

- `main.odin` — Entrypoint, agent loop, interactive REPL, and slash commands
- `auth.odin` — OAuth device flow, token exchange/refresh, credential persistence, base URL extraction
- `copilot.odin` — `/models`, `/chat/completions`, `/responses`, and `/v1/messages` (blocking and SSE streaming)
- `http.odin` — Thin `vendor:curl` HTTP client (buffered + streaming callback)
- `tools.odin` — Built-in coding tools (`read`, `write`, `edit`, `list_dir`, `find_files`, `grep`, `bash`)
- `session.odin` — Session serialization, listing, restoring, and auto-saving
- `compaction.odin` — Manual and automatic context compaction
- `settings.odin` — Persistent settings (`~/.config/mimir/settings.json`)
- `input.odin` — Raw-mode line editor, Tab completion, history, and live input queue
- `ui.odin` — Terminal UI rendering, status bar, and streaming output
- `platform_posix.odin` / `platform_windows.odin` — OS-specific terminal, signal, and shell handling
