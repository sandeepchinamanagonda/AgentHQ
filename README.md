# AgentHQ setup

One script to set up the Claude + Codex orchestration workflow on a fresh
laptop — Codex CLI, Claude Code, and the `codex-bridge-mcp` server that lets
Claude drive Codex directly (design → review → implement → verify), without
manually relaying messages between two separate AI tools.

## Quick start

```bash
git clone <this-repo-url> agent-hq-setup
cd agent-hq-setup
./setup.sh
```

That's it. The script is interactive and safe to re-run — it checks what's
already installed and skips ahead.

It will:
1. Check your OS (macOS or Linux — Windows users, see below).
2. **Install git automatically if it's missing** — no manual steps.
3. **Install Node.js 18+ automatically if it's missing**, via
   [nvm](https://github.com/nvm-sh/nvm) — no Homebrew, no sudo password
   needed for this part.
4. Create a base folder at `~/Desktop/AgentHQ` (customize with `--name`).
5. Install Codex CLI (tries npm first, falls back to OpenAI's official
   installer automatically if npm produces a broken binary — common on
   corporate/proxied networks).
6. **Prompt you to log in to Codex** (`codex login`) — this opens a browser.
   Use your ChatGPT Plus/Pro/Team account (no extra cost) or set
   `OPENAI_API_KEY` yourself beforehand for API billing instead.
7. Install Claude Code the same way (npm, with the same automatic fallback).
8. Copy the `codex-bridge-mcp` server into your base folder and install its
   dependencies.
9. Ask which project repo to wire it up to, and register it with Claude Code.
10. Run a live end-to-end test so you know it actually works before relying
    on it.

You only ever need to do two things by hand: **log in to Codex** when the
browser opens, and **log in to Claude Code** the first time you run `claude`
afterward. Everything else — git, Node, both CLIs, the bridge server — is
installed automatically.

On macOS, installing git may prompt for your Mac login password once (this
is normal — it's `softwareupdate` installing Command Line Tools, not
anything this script does with your credentials).

## After setup

```bash
cd /path/to/your/project   # the repo you pointed the script at
claude
```

Inside Claude Code, run `/mcp` — you should see `codex-bridge` listed as
connected. From there, ask Claude to use the `codex_review` or
`codex_implement` tools against a `SPEC.md` in your repo.

## Options

```bash
./setup.sh --name MyFolderName      # base folder name (default: AgentHQ)
./setup.sh --repo /path/to/repo     # skip the interactive repo prompt
```

## Adding more project repos later

The bridge server only needs to be set up once. To point it at another repo:

```bash
cd /path/to/another/repo
claude mcp add codex-bridge \
  --env "CODEX_BRIDGE_REPO_DIR=$(pwd)" \
  -- node ~/Desktop/AgentHQ/codex-bridge-mcp/src/index.js
```

(Adjust the path if you used a custom `--name`.)

## Windows

This script is bash-based (macOS/Linux). Windows users should install
[WSL](https://learn.microsoft.com/windows/wsl/install) and run it from
inside a WSL terminal.

## Requirements

Just an internet connection and admin rights on your Mac/Linux machine
(needed for the one-time git install). The script installs everything
else — git, Node.js, Codex CLI, Claude Code — itself.

You'll need a ChatGPT account (for Codex) and an Anthropic/Claude account
(for Claude Code) to log in with when prompted.

## Known gotchas

- **Corporate/proxied npm registries can silently break installs.** If
  `npm install -g` reports success but the tool fails at runtime with a
  "missing optional dependency" error, your npm registry dropped the
  platform-specific binary package. This script detects that and falls
  back to the vendor's official installer automatically — you shouldn't
  need to do anything, but if it still fails, try the fallback installer
  manually:
  - Codex: `curl -fsSL https://chatgpt.com/codex/install.sh | sh`
  - Claude Code: `curl -fsSL https://claude.ai/install.sh | sh`
- **Enterprise-managed Codex accounts** may show a warning about
  `approval_policy` falling back to `OnRequest`. In practice this does not
  block ordinary in-workspace file edits — only riskier actions (network
  calls, work outside the repo) may hit a real approval wall, which
  `codex_implement` can't answer since it runs non-interactively. Keep
  implementation tasks scoped to in-repo file changes.
- **`codex_implement` needs a real git repo** with at least one commit —
  an empty repo with zero commits can behave oddly with `git diff`. Make
  an initial commit (even just a README) before running implementation
  tasks against a brand-new repo.
