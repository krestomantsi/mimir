# mimir

Minimal coding agent harness supporting GitHub Copilot, Google Gemini, Ollama (local/remote), and ABS SIERRA, written in [Odin](https://odin-lang.org/) using only Odin's `core:` standard library and `vendor:curl` (system `libcurl` for HTTPS/TLS).
This was made because I needed a harness that was minimal, with no js dependencies/runtime so i can easily run it on my rasberry-pi. Also for fun.

![mimir interactive terminal UI in Catppuccin Latte theme](assets/hero.svg)

## Features

### Fast Startup, Low Memory & Tiny Binary

`mimir` compiles directly to a native ~1.5 MiB executable with no interpreter or JIT warmup. It starts instantaneously and stays between **18–79 MiB** peak RSS on real multi-step coding tasks (see [Benchmarks](#benchmarks)), making it comfortable on everything from laptops to a Raspberry Pi.

![mimir footprint and memory comparison](assets/footprint.svg)

### Zero Runtime Dependencies

- **No Node.js, Bun, or Python runtime** required.
- **Pure-Odin built-in coding tools** (`read`, `write`, `edit`, `list_dir`, `find_files`, `grep`, `bash`) — no external `ripgrep`, `fd`, or `ls` binaries needed.
- **Self-contained Windows release**: `mimir.exe` statically links `vendor:curl` (no external `libcurl.dll`); Linux builds only need system `libcurl` and `zlib`.

### Native Terminal LaTeX Math Rendering

Built-in recursive-descent LaTeX parser and 2D Unicode box renderer (`math.odin`) — no external TeX engine or terminal image protocol required:

- Renders **inline** (`$...$`, `\(...\)`) and **display** (`$$...$$`, `\[...\]`) math: stacked fractions, binomials, square & n-th roots, superscripts/subscripts, big operators (`\sum`, `\int`, `\prod`), matrices (`pmatrix`, `cases`, etc.), accents, and styles (`\mathbb`, `\mathcal`, `\mathbf`).
- **False-positive safe**: leaves currency (`$5`, `$10–$20`), shell variables (`$HOME`), and inline `` `code spans` `` untouched, and automatically collapses wide 2D equations to 1D Unicode on narrow terminals.

![mimir native terminal LaTeX math rendering](assets/math-preview.svg)

### Completion Notifications for Zellij & Herdr

`mimir` automatically detects your terminal host at launch (`notify.odin`) and alerts you when long-running responses finish — even when Zellij is nested inside Herdr:

- **Zellij**: sends native toast alerts via `zellij prompt notify` and automatically enables Zellij scrollback-safe rendering.
- **herdr-app / herdr-core**: emits live **OSC 7501** agent status transitions (`working` → `done` / `error` / `idle`).
- **herdr TUI**: triggers `herdr notification show` with completion sounds.
- **Any compatible terminal**: supports standard **OSC 9** notifications when forced with `/notify on`.
- Configure or test anytime with `/notify [auto|on|off|test]`.

![mimir notifications for Zellij and Herdr](assets/notifications.svg)

### More Built-In Capabilities

- **Multi-Provider Support**: Switch between GitHub Copilot (OAuth device flow + Enterprise), Google Gemini, Ollama (local/remote), and ABS SIERRA mid-session with `/provider`.
- **Sub-Agents & Parallel Execution**: Spawn isolated `explore` (read-only, concurrent) and `worker` (full coding, optional `git worktree` isolation) sub-agents via `/subagent` and `/parallel`.
- **Full Session Lifecycle & Context Compaction**: Auto-saving sessions under `~/.config/mimir/sessions/`, search (`/sessions`), `/restore`, `/fork`, `/rewind`, Markdown/HTML `/export`, and automatic or manual `/compact`.
- **Live Input Queue & Raw-Mode TUI**: Type and queue follow-up prompts while the agent is still working (`/queue`), Tab autocomplete for slash commands, command history, and a pinned status bar.
- **34 Built-In Color Themes**: Includes Catppuccin (`catppuccin-latte`, `mocha`, `macchiato`, `frappe`), Rose Pine, Kanagawa, Tokyo Night, GitHub Dark/Light, Everforest, Vesper, Deepwhite, Nvluna, and more (`/theme`).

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

Other interactive commands: `/provider`, `/theme`, `/notify [auto|on|off|test]`, `/settings`, `/system-prompt`, `/sessions [query]`, `/save [id]`, `/restore [id|#|last]`, `/fork [turn#] [id]`, `/rewind [turn#]`, `/export [path.md|path.html]`, `/subagent`, `/parallel`, `/compact [instructions]`, `/queue [clear]`, `/clear`, `/help`, `/quit`.

## Benchmarks

*In general benchmarks are useless and must not be taken seriously. At best they are an indication of the order of magnitude of how mimir/omp perform.*
Below is a comparison of `mimir` and [`omp`](https://github.com/can1357/oh-my-pi) (`v19.4.9`, default configuration) on three multi-step coding tasks using GitHub Copilot's `gemini-4-neon` model.

### Methodology

- **Machine**: Linux x86-64 (WSL2, Intel Core i7-11850H, 16 vCPUs)
- **Harnesses**:
  - `mimir`: built from source at commit `15982b6` with `odin build . -out:mimir -o:speed` (1.46 MiB binary)
  - `omp`: `v19.4.9` (default settings, no custom extensions or MCP servers)
- **Model, Reasoning Effort & Pricing**:
  - Both harnesses run GitHub Copilot's `gemini-4-neon` and calculate cost using identical Copilot billing rates: `$3.00 / 1M` uncached input tokens, `$0.15 / 1M` cached input tokens, and `$15.00 / 1M` output tokens.
  - **Reasoning effort parity**: `omp v19.4.9` marks `github-copilot/gemini-4-neon` with `compatConfig.supportsReasoningEffort: false`, so it omits `reasoning_effort` regardless of `--thinking` and always receives Copilot's server-default reasoning effort (~2.5K output tokens on a control math prompt across `off`/`low`/`medium`/`high`/`xhigh`). To compare apples-to-apples at identical reasoning effort, the primary `mimir` runs below use `--think off` (which also omits `reasoning_effort`, matching Copilot's server default). For reference, `mimir --think low` (which actively sends `"reasoning_effort": "low"`) is also shown separately.
- **Run Protocol**: 3 runs per task per configuration, each in a fresh temporary workspace (`mktemp -d`) and independently verified after completion.
- **Metrics**:
  - **Total Time**: Wall-clock elapsed time from process launch to exit.
  - **Max Memory (`VmHWM`)**: Peak resident set size of the harness process itself, sampled from `/proc/<pid>/status` (`VmHWM`) every 20 ms. (Measuring the harness process directly avoids conflating harness memory with child build tools such as `odin test`/`odin build`, which peak at ~455 MiB RSS in both harnesses.)
  - **Tool Calls**: Total tool invocations recorded in `mimir`'s session JSON / `omp`'s `--mode json` event stream (no subagents were spawned in any run).
  - **Total Cost**: Cumulative USD cost across all turns in the run.

### Results (Median of 3 Runs, Matched Server-Default Reasoning Effort)

All 27/27 runs (18 matched-effort + 9 `mimir --think low`) passed independent verification.

| Task | Harness | Pass | Total Time (median) | Max Memory (`VmHWM`) | Tool Calls | Total Cost |
| :--- | :--- | :---: | ---: | ---: | ---: | ---: |
| **1. Codebase Audit** *(read-only + `odin test`)* | **mimir** *(default effort)* | 3/3 | **81.86s** | **79.0 MiB** | **15** | **$0.1980** |
| | **omp** *(default effort)* | 3/3 | 83.62s | 366.9 MiB | 16 | $0.2352 |
| | *mimir (`--think low`)* | *3/3* | *54.73s* | *70.7 MiB* | *13* | *$0.1158* |
| **2. Feature + Tests** *(Odin CLI subcommand)* | **mimir** *(default effort)* | 3/3 | **147.22s** | **33.7 MiB** | **17** | **$0.3715** |
| | **omp** *(default effort)* | 3/3 | 181.80s | 355.7 MiB | 23 | $0.4913 |
| | *mimir (`--think low`)* | *3/3* | *102.91s* | *28.1 MiB* | *14* | *$0.2410* |
| **3. Greenfield SQL Engine** *(Python + 20+ tests)* | **mimir** *(default effort)* | 3/3 | 234.71s | **18.2 MiB** | **8** | $0.4743 |
| | **omp** *(default effort)* | 3/3 | **212.36s** | 321.1 MiB | 13 | **$0.4656** |
| | *mimir (`--think low`)* | *3/3* | *150.20s* | *17.8 MiB* | *9* | *$0.3813* |

<details>
<summary>Per-run raw measurements (all 27 runs)</summary>

| Task | Harness | Run | Time | Max Memory (`VmHWM`) | Tree Max RSS | Turns | Tool Calls | Cost (USD) | Verified |
| :--- | :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| 1. Codebase Audit | mimir (default) | 1 | 72.24s | 79.0 MiB | 453.7 MiB | 5 | 15 | $0.1731 | pass |
| 1. Codebase Audit | mimir (default) | 2 | 83.69s | 94.9 MiB | 453.0 MiB | 5 | 17 | $0.2879 | pass |
| 1. Codebase Audit | mimir (default) | 3 | 81.86s | 64.4 MiB | 454.0 MiB | 4 | 14 | $0.1980 | pass |
| 1. Codebase Audit | omp (default) | 1 | 83.36s | 358.4 MiB | 453.9 MiB | 4 | 18 | $0.2411 | pass |
| 1. Codebase Audit | omp (default) | 2 | 84.62s | 373.3 MiB | 453.8 MiB | 4 | 16 | $0.2318 | pass |
| 1. Codebase Audit | omp (default) | 3 | 83.62s | 366.9 MiB | 454.5 MiB | 4 | 16 | $0.2352 | pass |
| 1. Codebase Audit | mimir (`low`) | 1 | 47.84s | 83.2 MiB | 453.8 MiB | 4 | 15 | $0.1108 | pass |
| 1. Codebase Audit | mimir (`low`) | 2 | 55.08s | 54.5 MiB | 453.2 MiB | 4 | 13 | $0.1422 | pass |
| 1. Codebase Audit | mimir (`low`) | 3 | 54.73s | 70.7 MiB | 454.1 MiB | 4 | 13 | $0.1158 | pass |
| 2. Feature + Tests | mimir (default) | 1 | 151.07s | 39.4 MiB | 457.6 MiB | 14 | 21 | $0.3600 | pass |
| 2. Feature + Tests | mimir (default) | 2 | 147.22s | 33.7 MiB | 456.7 MiB | 10 | 16 | $0.3715 | pass |
| 2. Feature + Tests | mimir (default) | 3 | 147.09s | 30.2 MiB | 456.4 MiB | 11 | 17 | $0.4390 | pass |
| 2. Feature + Tests | omp (default) | 1 | 169.20s | 355.7 MiB | 457.1 MiB | 13 | 23 | $0.4244 | pass |
| 2. Feature + Tests | omp (default) | 2 | 181.80s | 349.4 MiB | 457.6 MiB | 16 | 26 | $0.4913 | pass |
| 2. Feature + Tests | omp (default) | 3 | 192.29s | 359.5 MiB | 456.5 MiB | 15 | 21 | $0.5073 | pass |
| 2. Feature + Tests | mimir (`low`) | 1 | 102.91s | 27.0 MiB | 456.9 MiB | 9 | 14 | $0.2313 | pass |
| 2. Feature + Tests | mimir (`low`) | 2 | 109.42s | 34.0 MiB | 455.5 MiB | 10 | 15 | $0.2410 | pass |
| 2. Feature + Tests | mimir (`low`) | 3 | 99.28s | 28.1 MiB | 456.0 MiB | 8 | 14 | $0.2577 | pass |
| 3. Greenfield SQL | mimir (default) | 1 | 333.52s | 17.9 MiB | 18.2 MiB | 8 | 7 | $0.4570 | pass |
| 3. Greenfield SQL | mimir (default) | 2 | 225.02s | 18.2 MiB | 18.1 MiB | 9 | 8 | $0.4743 | pass |
| 3. Greenfield SQL | mimir (default) | 3 | 234.71s | 18.2 MiB | 18.3 MiB | 11 | 10 | $0.5035 | pass |
| 3. Greenfield SQL | omp (default) | 1 | 198.74s | 321.1 MiB | 320.8 MiB | 5 | 7 | $0.4455 | pass |
| 3. Greenfield SQL | omp (default) | 2 | 212.36s | 322.9 MiB | 322.9 MiB | 8 | 13 | $0.4656 | pass |
| 3. Greenfield SQL | omp (default) | 3 | 221.54s | 310.3 MiB | 309.6 MiB | 8 | 14 | $0.4838 | pass |
| 3. Greenfield SQL | mimir (`low`) | 1 | 150.20s | 17.8 MiB | 18.1 MiB | 7 | 9 | $0.3813 | pass |
| 3. Greenfield SQL | mimir (`low`) | 2 | 160.97s | 17.9 MiB | 18.1 MiB | 9 | 9 | $0.3824 | pass |
| 3. Greenfield SQL | mimir (`low`) | 3 | 127.44s | 17.7 MiB | 18.1 MiB | 3 | 6 | $0.2861 | pass |

</details>

### Reproducing the Benchmarks

Each run uses the exact CLI invocations below inside a fresh temporary directory (`mktemp -d`; populated with a copy of this repository for Tasks 1–2, or empty for Task 3):

```sh
# mimir — matched server-default reasoning effort (omits reasoning_effort)
./mimir run --provider copilot --model gemini-4-neon --think off "<PROMPT>"

# mimir — explicit low reasoning effort
./mimir run --provider copilot --model gemini-4-neon --think low "<PROMPT>"

# omp — server-default reasoning effort (metrics parsed from JSONL turn_end events)
omp -p --mode json --no-session --model github-copilot/gemini-4-neon --auto-approve "<PROMPT>"
```

<details>
<summary>Exact prompts & verification checks for all 3 tasks</summary>

#### Task 1: Multi-file Codebase Audit (Read-only + Test Run)
- **Workspace**: Clean copy of `mimir` (commit `15982b6`).
- **Verification**: Exit code 0, non-empty Markdown report covering all 5 sections, no modified files.
- **Prompt**:
```text
Audit this repository and produce a concise Markdown report with the following 5 sections:
1. **Built-in Tools**: List every built-in tool defined in `tools.odin` with its required and optional parameters.
2. **Slash Commands**: List every slash command in `main.odin` and verify whether each has a matching autocomplete entry in `input.odin` (note any discrepancies).
3. **Providers & Wire Protocols**: List every provider in the `Provider` enum and which HTTP endpoints/wire protocols each uses in `copilot.odin`.
4. **Concurrency**: List every mutex field in `App` and state the lock-ordering rule documented in the repository.
5. **Tests**: Run `odin test .` and report the exact pass/fail count and test names from `tools_test.odin`.
Do not modify any files.
```

#### Task 2: Feature Implementation & Unit Tests in Odin (`mimir stats`)
- **Workspace**: Fresh copy of `mimir` (commit `15982b6`) per run.
- **Verification**: Independent `odin test .`, `odin build . -out:mimir_test_bin`, and running `./mimir_test_bin stats --dir <synthetic_dir>` containing valid + corrupt JSON files.
- **Prompt**:
```text
Implement a new CLI subcommand `mimir stats [--dir <path>]` that scans saved session `.json` files in `~/.config/mimir/sessions` (or `--dir <path>` if provided), aggregates statistics across all valid session files (skipping corrupt/unreadable JSON files without crashing), and prints:
- total sessions
- total input tokens, cached tokens, output tokens, and total tokens
- total estimated cost in USD (formatted to 4 decimal places)
- per-model breakdown (session count, total tokens, total cost) sorted by session count descending.

Requirements:
1. Follow the repository's existing conventions in `AGENTS.md` (update `Command`, `parse_command`, `run()`, `usage()` in `main.odin`, and add helper/aggregation code in `session.odin` or a new `stats.odin`).
2. Write thorough unit tests in `stats_test.odin` covering: empty directory, aggregating multiple valid session files across multiple models, skipping malformed JSON files, and sorting the per-model breakdown.
3. Run `odin test .` and `odin build . -out:mimir` and ensure both succeed with zero errors.
```

#### Task 3: Greenfield Multi-module SQL Engine & Test Suite (Python)
- **Workspace**: Empty temporary directory per run.
- **Verification**: All 5 required files exist and `python3 -m unittest discover -s tests -v` exits 0 with all tests passing.
- **Prompt**:
```text
Create a standalone Python package `mini_db` (using only the Python standard library) that implements an in-memory relational SQL engine, split across:
- `mini_db/__init__.py` (exports `Database`, `QueryError`)
- `mini_db/lexer.py` (tokenizer for SQL keywords, identifiers, integer/float/string/null literals, operators, punctuation)
- `mini_db/parser.py` (recursive-descent parser into AST nodes)
- `mini_db/engine.py` (`Database.execute(sql)` supporting `CREATE TABLE`, `INSERT INTO`, `SELECT ... FROM ... [INNER JOIN ... ON ...] [WHERE ...] [ORDER BY ... [ASC|DESC]] [LIMIT ...]`, `UPDATE ... SET ... [WHERE ...]`, `DELETE FROM ... [WHERE ...]`, with `AND`/`OR`/`NOT` and `=`, `!=`, `<`, `<=`, `>`, `>=` predicates, plus `SELECT *` and column projections, raising `QueryError` on invalid syntax or unknown tables/columns)
- `tests/test_mini_db.py` (at least 20 `unittest` test cases covering every statement type, joins, complex boolean `WHERE` precedence, `ORDER BY`, `LIMIT`, `UPDATE`, `DELETE`, and `QueryError` edge cases).

Run `python3 -m unittest discover -s tests -v` and ensure all tests pass.
```

</details>

### Observations & Trade-offs

- **Memory footprint**: Because `mimir` is a native Odin binary, its peak process RSS stays between **17.7–94.9 MiB** (higher on Task 1 due to parallel multi-file reads/greps in memory; ~18 MiB on Task 3), compared to **310–373 MiB** for `omp`'s runtime. When tasks invoke heavy external compilers (`odin test`/`odin build`), overall process-tree RSS (~455 MiB) is dominated by the compiler in both harnesses.
- **Cost & wall-clock time at matched effort**: Once reasoning effort is matched (both omitting `reasoning_effort`), the two harnesses are much closer than a naive `--think low` vs `--thinking low` comparison suggests:
  - On **Task 1** (read-only audit), median wall-clock time is nearly identical (81.86s vs 83.62s), while `mimir` is ~16% cheaper ($0.1980 vs $0.2352) due to a smaller system prompt/tool schema (~3.2K vs ~11.4K initial input tokens).
  - On **Task 2** (multi-file Odin feature + tests), `mimir` is ~19% faster (147.22s vs 181.80s) and ~24% cheaper ($0.3715 vs $0.4913), completing in fewer turns (11 vs 15) and tool calls (17 vs 23).
  - On **Task 3** (greenfield Python), `omp` was slightly faster (212.36s vs 234.71s) and marginally cheaper ($0.4656 vs $0.4743) because ~22K output tokens ($15/1M) dominate both latency and cost, outweighing `mimir`'s smaller prompt prefix.
- **Reasoning effort control**: Because `mimir` sends `"reasoning_effort"` on `gemini-4-neon`, passing `--think low` cuts median cost by 20–42% and wall-clock time by 30–36% while still passing 9/9 verification checks. `omp v19.4.9` currently disables `reasoning_effort` for this model in its compat table (`supportsReasoningEffort: false`), so it cannot tune effort down on `gemini-4-neon` yet.
- **Scope & fairness**: `omp` includes a much broader default feature set (LSP integration, AST tools, skills, extensions, richer planning/TUI workflows) that adds baseline prompt and memory overhead even when unused on self-contained tasks like these. Conversely, on larger codebases where LSP diagnostics or AST rewriting save debugging iterations, those features can pay for themselves. Results will also vary with model choice, thinking level, and server-side latency.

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
- `math.odin` — Native LaTeX math parser and 2D Unicode box renderer
- `notify.odin` — Host detection and completion notifications (Zellij, herdr-app OSC 7501, herdr TUI, OSC 9)
- `input.odin` — Raw-mode line editor, Tab completion, history, and live input queue
- `ui.odin` — Terminal UI rendering, status bar, and streaming output
- `platform_posix.odin` / `platform_windows.odin` — OS-specific terminal, resize, signal, and shell handling
