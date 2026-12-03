# AGENTS.md

Repository guide for coding agents working on `mimir`.

## Project Overview

`mimir` is a minimal, fast GitHub Copilot coding agent harness written in [Odin](https://odin-lang.org/). It uses only Odin's `core:` standard library and `vendor:curl` (system `libcurl` for HTTPS/TLS).

## Build & Verify

```sh
# Fast development build / typecheck
odin build . -out:mimir

# Optimized release build (Linux / macOS)
odin build . -out:mimir -o:speed

# Windows build (links vendor:curl's bundled static libs; no external libcurl.dll needed)
odin build . -out:mimir.exe -o:speed

# Unit tests & cross-OS typechecks
odin test .
odin check . -target:windows_amd64
odin check . -target:linux_amd64
odin check . -target:darwin_arm64
```

Verify CLI help and non-network commands after changes:
```sh
./mimir help
./mimir system-prompt
./mimir settings
```

## Architecture & File Map

- `main.odin` — Entrypoint, CLI subcommands (`chat`, `run`/`ask`, `models`, `sessions`, `settings`, `system-prompt`, `login`, `help`), agent loop (`agent_run_prompt`), default system prompt builder (`build_default_system_prompt`, `effective_system_prompt`), and interactive REPL slash commands (`handle_slash_command`).
- `auth.odin` — GitHub OAuth device flow (`copilot_login_device_flow`), Copilot token exchange/refresh (`copilot_refresh_token`, `copilot_resolve_auth`), credential persistence (`~/.config/mimir/auth.json`), and proxy base URL resolution (`copilot_base_url`).
- `copilot.odin` — Model catalogue (`GET /models`), pricing/context limits, and SSE streaming + blocking inference across `/chat/completions`, `/responses`, and `/v1/messages`.
- `http.odin` — Thin `vendor:curl` HTTP client wrapper supporting buffered requests, streaming callbacks, and progress/cancellation callbacks.
- `tools.odin` — Built-in coding tools (`read`, `write`, `edit`, `list_dir`, `find_files`, `grep`, `bash`) and tool dispatch/truncation. All file exploration/search tools are pure Odin (no external `rg`/`find`/`ls` required).
- `tools_test.odin` — Unit tests for glob matching and built-in tools (`odin test .`).
- `platform_posix.odin` — POSIX (`#+build !windows`) terminal sizing (`ioctl`), raw mode (`termios`), stdin polling, `SIGINT` handling, and `/bin/sh` shell invocation.
- `platform_windows.odin` — Windows (`#+build windows`) console UTF-8/VT init, `GetConsoleScreenBufferInfo`, `ReadConsoleInputW` key translation, `SetConsoleCtrlHandler`, and `pwsh`/`powershell`/`cmd` shell resolution.
- `session.odin` — Session serialization, listing, loading, and auto-saving under `~/.config/mimir/sessions/`.
- `compaction.odin` — Manual and automatic context compaction using structured checkpoint summaries.
- `settings.odin` — Persistent configuration loading/saving (`~/.config/mimir/settings.json`).
- `input.odin` — Raw-mode line editor, Tab autocomplete (`SLASH_COMMANDS`, `collect_completions`), command history, and background live input queue capture while tasks run.
- `ui.odin` — Terminal UI rendering (streaming cursor, tool call/result formatting, status bar, pinned task queue footer, colors).

## Coding Conventions

- Package name is `package mimir` across all `.odin` files at the repo root.
- **Allocators**:
  - `context.temp_allocator` is freed per turn / per REPL command (`free_all(context.temp_allocator)`). Use it for transient strings, JSON parsing, and formatting.
  - `app_session_allocator(app)` (`app.session_arena`) owns conversation turns and tool outputs; it is reset on `/clear` or session restore.
  - `context.allocator` is used for long-lived `App` fields (e.g., `app.model`, `app.auth`, `app.base_url`, `app.models`, queued messages).
- **Concurrency / UI locking**: When locking both `app.ui.mu` and `app.queue_mu`, always acquire `app.ui.mu` first to avoid deadlocks.
- **Adding a slash command**:
  1. Add an enum value to `Slash_Command` in `main.odin`.
  2. Map the command string(s) in `parse_slash_command` in `main.odin`.
  3. Handle the case in `handle_slash_command` and update `/help` output and `usage()` in `main.odin`.
  4. Add its entry to `SLASH_COMMANDS` and handle the new enum case in `collect_completions` in `input.odin`.
- **Adding a CLI subcommand**:
  1. Add an enum value to `Command` in `main.odin`.
  2. Parse it in `parse_command`, dispatch it in `run()`, and document it in `usage()`.

## Constraints

- Keep dependencies strictly limited to Odin `core:` and `vendor:curl`.
- Never commit secrets or auth tokens (`~/.config/mimir/auth.json` is stored outside the repo with `0600` permissions).
- Rebuild and test with `odin build . -out:mimir` after modifying any `.odin` file.
