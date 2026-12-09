# mimir

Minimal coding agent harness supporting GitHub Copilot, Google Gemini, Ollama (local/remote), and ABS SIERRA, written in [Odin](https://odin-lang.org/) using only Odin's `core:` standard library and `vendor:curl` (system `libcurl` for HTTPS/TLS).
This was made because I needed a harness that was minimal, with no js dependencies/runtime so i can easily run it on my rasberry-pi. Also for fun.

## Installation

### Prebuilt Binaries

Download the latest archive for your platform from [GitHub Releases](https://github.com/krestomantsi/mimir/releases):

| Platform | Architecture | Archive |
| :--- | :--- | :--- |
| **Linux** | x86_64 (`amd64`) | `mimir-linux-amd64.tar.gz` |
| **Linux** | ARM64 (`aarch64`, e.g. Raspberry Pi) | `mimir-linux-arm64.tar.gz` |
| **Windows** | x86_64 (`amd64`)* | `mimir-windows-amd64.zip` |

*\*Odin does not currently have a native `windows_arm64` target; Windows on ARM64 runs the `windows-amd64` binary via x64 emulation.*

**Linux** (requires system `libcurl` and `zlib` at runtime):

```sh
tar -xzf mimir-linux-amd64.tar.gz   # or mimir-linux-arm64.tar.gz
install -Dm755 mimir ~/.local/bin/mimir
```

**Windows** (self-contained `mimir.exe`, no external `libcurl.dll` needed):

Extract `mimir-windows-amd64.zip` and add the folder containing `mimir.exe` to your `PATH`.

### Nix

Build from a local clone:

```sh
nix-build
./result/bin/mimir
```

Install into your user profile:

```sh
nix-env -if .
```

Or use it in your NixOS / Home Manager configuration:

```nix
let
  mimir = import (builtins.fetchTarball "https://github.com/krestomantsi/mimir/archive/main.tar.gz") {
    inherit pkgs;
  };
in
{
  environment.systemPackages = [ mimir ];
}
```

### Build from Source

Requires [Odin](https://odin-lang.org/). On Linux, also install `libcurl` and `zlib` development packages (e.g. `libcurl4-openssl-dev zlib1g-dev` on Debian/Ubuntu).

```sh
# Linux / macOS
odin build . -out:mimir -o:speed

# Windows (links vendor:curl's bundled static libs; no external libcurl.dll needed)
odin build . -out:mimir.exe -o:speed
```

Or enter a development shell with Nix:

```sh
nix-shell
odin build . -out:mimir -o:speed
```

## Usage

Start an interactive session with `./mimir` (supports Tab autocomplete for `/` commands):

### 1. Authenticate / Connect a Provider

```text
# GitHub Copilot (OAuth device flow)
/login
/login --enterprise company.ghe.com

# Google Gemini (or set GEMINI_API_KEY / GOOGLE_API_KEY)
/login gemini --key <api-key>

# Ollama (local or remote; defaults to http://127.0.0.1:11434)
/login ollama
/login ollama --url http://192.168.1.50:11434

# ABS SIERRA (or set SIERRA_API_KEY)
/login sierra --key <api-key>
```

Switch between configured providers at any time with `/provider [copilot|gemini|sierra|ollama]` or `--provider <name>`.

For GitHub Copilot, `/login` runs the GitHub OAuth device flow, exchanges the GitHub token for a short-lived Copilot API token via `GET https://api.github.com/copilot_internal/v2/token`, and refreshes it automatically when within 5 minutes of expiry. Credentials are saved to `~/.config/mimir/auth.json` (mode `0600`).

Auth resolution order (when `--provider` is not specified):
1. `SIERRA_API_KEY` / `GEMINI_API_KEY` (or `GOOGLE_API_KEY`) / `COPILOT_GITHUB_TOKEN` environment variables
2. `~/.config/mimir/auth.json` (uses its active `provider`)
3. `~/.pi/agent/auth.json` (Copilot fallback if already authenticated with `pi`)

### 2. Fetch the Model Catalogue

```text
/models
```

Lists models available to your active provider (including Copilot subscription models with context limits and supported endpoints, Gemini models, or Ollama models via `/api/tags` and `/api/show` `num_ctx`).

### 3. Configure, Theme, and Save Settings

In an interactive session, change the active model, thinking mode, or color theme and persist the current options:

```text
/model gpt-5.3-codex
/think high
/theme rose-pine
/save-settings
```

Settings are saved to `~/.config/mimir/settings.json` and loaded automatically on startup. The file includes the provider, model, thinking level, color theme, API mode, system prompt, max turns, request/idle timeouts, compaction settings, and whether coding tools are enabled. CLI flags still override their corresponding saved values.

Other interactive commands: `/provider`, `/theme`, `/settings`, `/system-prompt`, `/sessions [query]`, `/save [id]`, `/restore [id|#|last]`, `/fork [turn#] [id]`, `/rewind [turn#]`, `/export [path.md|path.html]`, `/subagent`, `/parallel`, `/compact [instructions]`, `/queue [clear]`, `/clear`, `/help`, `/quit`.

## Benchmark Comparison

Measured on Linux (x86-64) running the same tool-use task across `mimir`, `pi` (v1.6.1), and `opencode` (v1.19.6) using GitHub Copilot's `gemini-4-neon` (median of 3 runs via `/usr/bin/time`):

> **Prompt:** `"Read README.md and count how many '##' headings it contains. Reply with only the integer."`

| Harness | Task Time (median) | Startup (`--help`) | Peak RAM (Max RSS) | Binary / Package Size |
| :--- | ---: | ---: | ---: | ---: |
| **mimir** | **6.51s** | **5.1 ms** | **16.6 MiB** | **984 KiB** (single binary, dynamic `libcurl`) |
| **pi** | 8.54s | 1253.5 ms | 155.3 MiB | 230 MiB (120 MiB Node.js + 110 MiB JS/deps) |
| **opencode** | 12.32s | 757.5 ms | 483.8 MiB | 206 MiB (single bundled binary) |

*Note: Dont take these benchmarks seriously. Most of the task wall-clock time is server-side LLM inference latency (which varies across runs); `mimir`'s lower total time comes from near-instant startup, lower harness overhead, and a smaller tool/prompt payload.*

## Files

- `main.odin` — Entrypoint, agent loop, interactive REPL, and slash commands
- `auth.odin` — Multi-provider auth (Copilot OAuth device flow/refresh, Gemini, Ollama, SIERRA), credential persistence, base URL resolution
- `copilot.odin` — Model catalogue and streaming/blocking inference across Copilot (`/chat/completions`, `/responses`, `/v1/messages`), Gemini, Ollama (`/api/tags`, `/api/show`, `/api/chat`), and SIERRA
- `http.odin` — Thin `vendor:curl` HTTP client (buffered + streaming callback + idle/total timeouts)
- `tools.odin` — Built-in coding tools (`read`, `write`, `edit`, `list_dir`, `find_files`, `grep`, `bash`, `subagent`, `subagents`)
- `subagent.odin` — Isolated single and parallel sub-agent execution with optional git worktree isolation
- `session.odin` — Session serialization, listing, restoring, forking, rewinding, exporting, and auto-saving
- `compaction.odin` — Manual and automatic context compaction
- `settings.odin` — Persistent settings (`~/.config/mimir/settings.json`)
- `themes.odin` — Built-in color themes and terminal palette rendering
- `input.odin` — Raw-mode line editor, Tab completion, history, and live input queue
- `ui.odin` — Terminal UI rendering, status bar, and streaming output
- `platform_posix.odin` / `platform_windows.odin` — OS-specific terminal, resize, signal, and shell handling
