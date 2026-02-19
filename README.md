# GhostLoop

A continuous AI development loop that drives build iteration through multiple AI backends. Designed to run indefinitely (or for N iterations), automatically cooling down providers that hit rate limits and falling back to the next available one.

---

## Quick Start

```bash
# Clone into your tools directory
git clone https://github.com/ghostloop/ghostloop ~/code/ghostloop

# In your project, create a prompt file and run one iteration
echo "Fix the failing test in src/main.zig." > PROMPT.md
DRY_RUN=1 ~/code/ghostloop/ghostloop.sh 1
```

Or add a `.ghostloop.json` to your project for repeatable config (see [Config Schema](#config-schema)), then create a thin wrapper:

```bash
#!/usr/bin/env bash
GHOSTLOOP_BIN="${GHOSTLOOP_BIN:-"$HOME/code/ghostloop/ghostloop.sh"}"
[ -f "$GHOSTLOOP_BIN" ] || { echo "ghostloop not found at $GHOSTLOOP_BIN" >&2; exit 1; }
export ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "$GHOSTLOOP_BIN" "$@"
```

---

## Installation

GhostLoop has no installer. Clone the repo and point `GHOSTLOOP_BIN` at the script:

```bash
git clone https://github.com/ghostloop/ghostloop ~/code/ghostloop
export GHOSTLOOP_BIN="$HOME/code/ghostloop/ghostloop.sh"
```

**Dependencies:**
- `bash` 4.0+
- `git`, `awk`, `sed`, `find`, `wc`, `head`, `tail` (standard POSIX tools)
- `jq` — required to parse `.ghostloop.json` (optional if you use env vars only)
- One or more AI backends (see [Backends](#backends))

---

## Usage

```
ghostloop.sh [OPTIONS] [ITERATIONS]

Options:
  --help              Show help and exit
  --config FILE       Use FILE instead of .ghostloop.json
  --dry-run           Simulate backend calls (no real API requests)

Arguments:
  ITERATIONS          Number of iterations (default: 0 = run forever)

Environment:
  ROOT                Project root (default: current directory)
  DRY_RUN=1           Enable dry-run mode
  GHOSTLOOP_CONFIG    Override path to .ghostloop.json
```

---

## Config Schema

Create `.ghostloop.json` in your project root. All fields are optional — omit any you want to leave at the built-in default.

```json
{
  "_comment": "GhostLoop project config. All fields optional.",

  "system_prompt_file": "PROMPT.md",
  "include_dirs": ["src", "tests"],
  "backends": "claude,codex",
  "memory_namespace_prefix": "myorg/myrepo",
  "sleep_seconds": 20,
  "max_file_lines": 220,
  "max_total_snapshot_kb": 768,

  "models": {
    "codex":  "gpt-5.2-codex",
    "claude": "claude-opus-4-6",
    "gemini": "gemini-2.0-flash",
    "openai": "gpt-4o",
    "ollama": "llama3.2"
  },

  "custom_script": "./scripts/my_ai_wrapper.sh"
}
```

**Config precedence (highest to lowest):**
1. Environment variables
2. `.ghostloop.json` (or `--config FILE`)
3. Built-in defaults

---

## Backends

### `claude` (default)
Uses the [Claude Code CLI](https://github.com/anthropics/claude-code).

**Prerequisites:** `claude` CLI installed and authenticated.

**Relevant env vars:**
- `CLAUDE_MODEL` — model ID (default: `claude-opus-4-6`)
- `CLAUDE_BYPASS_PERMISSIONS=1` — pass `--dangerously-skip-permissions`
- `CLAUDE_MAX_BUDGET_USD` — budget cap per call

---

### `codex`
Uses the [OpenAI Codex CLI](https://github.com/openai/codex).

**Prerequisites:** `codex` CLI installed and authenticated.

**Relevant env vars:**
- `CODEX_MODEL` — model ID (default: `gpt-5.2-codex`)
- `CODEX_FULL_AUTO=1` — pass `--full-auto`
- `CODEX_BYPASS_SANDBOX=1` — pass `--dangerously-bypass-approvals-and-sandbox`

---

### `gemini`
Uses the [Gemini CLI](https://github.com/google-gemini/gemini-cli).

**Prerequisites:** `gemini` CLI installed and authenticated.

**Relevant env vars:**
- `GEMINI_MODEL` — model ID (default: `gemini-2.0-flash`)
- `GEMINI_YOLO=1` — pass `--yolo`

---

### `openai`
Calls OpenAI models via `llm` CLI (preferred) or direct API with `curl`.

**Prerequisites:**
- Option A: [`llm` CLI](https://llm.datasette.io/) with an OpenAI plugin — `pip install llm && llm install llm-openai`
- Option B: `OPENAI_API_KEY` env var set + `jq` and `curl` available

**Relevant env vars:**
- `OPENAI_MODEL` — model ID (default: `gpt-4o`)
- `OPENAI_API_KEY` — required for curl fallback

---

### `aider`
Uses [aider](https://aider.chat) to edit files directly from a prompt. Aider
modifies your working tree in place; no patch extraction is needed.

**Prerequisites:** `aider` installed — `pip install aider-chat`

**Relevant env vars:**
- `AIDER_MODEL` — model flag passed as `--model`
- `AIDER_EXTRA_FLAGS` — additional flags, space-separated

---

### `ollama`
Runs a local model via [Ollama](https://ollama.ai).

**Prerequisites:** `ollama` installed and running; desired model pulled.

```bash
ollama pull llama3.2
```

**Relevant env vars:**
- `OLLAMA_MODEL` — model name (default: `llama3.2`)

---

### `custom`
Runs a user-supplied script. The prompt is piped to stdin; the response is read from stdout.

**Config / env:**
- `custom_script` in `.ghostloop.json` or `CUSTOM_SCRIPT` env var
- Must be executable; relative paths are resolved against `ROOT`

Example script (`scripts/my_ai.sh`):
```bash
#!/usr/bin/env bash
# Read prompt from stdin, write response to stdout
exec python3 -c "import sys, openai; print(openai.chat(sys.stdin.read()))"
```

---

## Environment Variable Reference

| Variable | Default | Description |
|---|---|---|
| `ROOT` | `.` | Project root directory |
| `SYSTEM_PROMPT_FILE` | `$ROOT/PROMPT.md` | Path to system prompt |
| `BACKENDS` | `claude` | Comma-separated list of backends |
| `INCLUDE_DIRS` | `src` | Space-separated dirs included in snapshot |
| `SLEEP_SECONDS` | `20` | Sleep between successful iterations |
| `MAX_FILE_LINES` | `220` | Max lines per file in snapshot |
| `MAX_TOTAL_SNAPSHOT_KB` | `768` | Max snapshot size before truncation |
| `APPLY_PATCHES` | `0` | Apply `BEGIN_PATCH/END_PATCH` blocks |
| `AUTO_COMMIT` | `0` | Auto-commit after each successful iteration |
| `DRY_RUN` | `0` | Simulate without calling backends |
| `MEMORY_AWARE_PROMPT` | `1` | Inject MCP memory instructions into prompt |
| `MEMORY_NAMESPACE_PREFIX` | auto | `org/repo` prefix for memory namespacing |
| `GHOSTLOOP_CONFIG` | `.ghostloop.json` | Override config file path |
| `CODEX_MODEL` | `gpt-5.2-codex` | Codex model |
| `CLAUDE_MODEL` | `claude-opus-4-6` | Claude model |
| `GEMINI_MODEL` | `gemini-2.0-flash` | Gemini model |
| `OPENAI_MODEL` | `gpt-4o` | OpenAI model (via llm or curl) |
| `OLLAMA_MODEL` | `llama3.2` | Ollama model |
| `CUSTOM_SCRIPT` | — | Path to custom backend script |
| `AIDER_MODEL` | — | Model flag for aider |
| `AIDER_EXTRA_FLAGS` | — | Extra flags for aider |

---

## Thin Wrapper Pattern

Projects should not copy `ghostloop.sh`. Instead, commit a thin wrapper that delegates to your installed copy:

```bash
#!/usr/bin/env bash
# ghostloop.sh — thin wrapper for this project
set -u
GHOSTLOOP_BIN="${GHOSTLOOP_BIN:-"$HOME/code/ghostloop/ghostloop.sh"}"
if [ ! -f "$GHOSTLOOP_BIN" ]; then
  echo "Error: ghostloop not found at $GHOSTLOOP_BIN" >&2
  exit 1
fi
export ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "$GHOSTLOOP_BIN" "$@"
```

Put your project config in `.ghostloop.json` alongside the wrapper.

---

## Cooldown Behavior

GhostLoop tracks per-backend cooldowns in `$OUT_DIR/state/`. When a backend
returns a rate/quota error, it is cooled down for the duration the error
message specifies (or `DEFAULT_LIMIT_COOLDOWN_SECONDS`, default 1800s).
Auth errors trigger a longer cooldown (`DEFAULT_AUTH_COOLDOWN_SECONDS`, default
6h). Any other non-zero exit triggers `DEFAULT_ERROR_COOLDOWN_SECONDS`
(default 120s).

When all backends are cooling down, GhostLoop sleeps until the soonest one
becomes available again, then resumes normally.

---

## Examples

See [`examples/`](examples/) for ready-to-use project configs:

- `examples/ghost-project/` — the ghost Zig shell project
- `examples/minimal/` — bare-minimum single-backend config
