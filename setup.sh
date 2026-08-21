#!/usr/bin/env bash
#
# AgentHQ setup — installs and wires up everything needed to run the
# Claude + Codex orchestration workflow on a fresh machine.
#
# What this does, in order:
#   1. Checks OS/architecture.
#   2. Installs git automatically if missing.
#   3. Installs Node.js 18+ automatically via nvm if missing (no Homebrew,
#      no sudo required for this step).
#   4. Creates the base folder on Desktop (default: AgentHQ).
#   5. Installs Codex CLI (npm first, verified; falls back to OpenAI's
#      official installer if npm silently produces a broken binary —
#      common on corporate/proxied npm registries).
#   6. Prompts for `codex login` if not already authenticated.
#   7. Installs Claude Code the same way (npm, verified, fallback installer).
#   8. Copies the codex-bridge-mcp server into the base folder and installs
#      its dependencies, then registers it with Claude Code for a target repo.
#   9. Runs a live smoke test end to end.
#
# The only manual steps are two browser logins: `codex login`, and Claude
# Code's own first-launch login (`claude`, after this script finishes).
#
# Safe to re-run — every step checks current state first and skips what's
# already done. Works on macOS and Linux. Windows users: run this inside WSL.
#
# Usage:
#   ./setup.sh                        # interactive, base folder = ~/Desktop/AgentHQ
#   ./setup.sh --name MyFolderName    # custom base folder name
#   ./setup.sh --repo /path/to/repo   # non-interactive target repo
#
set -euo pipefail

BOLD='\033[1m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; RED='\033[0;31m'; RESET='\033[0m'
step()  { echo -e "\n${BOLD}==> $1${RESET}"; }
ok()    { echo -e "${GREEN}✓${RESET} $1"; }
warn()  { echo -e "${YELLOW}!${RESET} $1"; }
fail()  { echo -e "${RED}✗ $1${RESET}"; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_NAME="AgentHQ"
TARGET_REPO=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) BASE_NAME="$2"; shift 2 ;;
    --repo) TARGET_REPO="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: ./setup.sh [--name FolderName] [--repo /path/to/target/repo]"
      exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

echo -e "${BOLD}AgentHQ setup${RESET}"
echo "This installs Codex CLI, Claude Code, and wires up the codex-bridge MCP server."

# ---------------------------------------------------------------------------
# 0. OS check
# ---------------------------------------------------------------------------
step "0/9  Checking operating system"

OS="$(uname -s)"
case "$OS" in
  Darwin) ok "macOS detected" ;;
  Linux)  ok "Linux detected" ;;
  *)
    fail "Unsupported OS: $OS. On Windows, install WSL (Windows Subsystem for Linux) and run this script inside it: https://learn.microsoft.com/windows/wsl/install"
    ;;
esac

ARCH="$(uname -m)"
echo "  Architecture: $ARCH"

# ---------------------------------------------------------------------------
# 1. git check — auto-install if missing, no manual steps needed
# ---------------------------------------------------------------------------
step "1/9  Checking git"

if command -v git >/dev/null 2>&1; then
  ok "git already installed ($(git --version))"
else
  warn "git not found. Installing automatically..."
  if [[ "$OS" == "Darwin" ]]; then
    # Triggers the GUI Command Line Tools installer if xcode-select --install
    # would normally require a click-through. This non-interactive path uses
    # softwareupdate directly, which needs sudo (you may be asked for your
    # Mac password once — that's normal, not a sign anything went wrong).
    echo "  Installing Xcode Command Line Tools (includes git). You may be"
    echo "  prompted for your Mac login password — that's expected."
    touch /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress 2>/dev/null || true
    CLT_PACKAGE=$(softwareupdate -l 2>/dev/null | grep -B 1 -E "Command Line Tools" | awk -F"\*" '/^ *\*/ {print $2}' | sed -e 's/^ *Label: //' -e 's/^ *//' | tail -n 1)
    if [[ -n "$CLT_PACKAGE" ]]; then
      sudo softwareupdate -i "$CLT_PACKAGE" --verbose || true
    fi
    rm -f /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress 2>/dev/null || true
    # Fallback: the interactive popup, in case the silent path above didn't work.
    if ! command -v git >/dev/null 2>&1; then
      xcode-select --install 2>/dev/null || true
      echo "  A system dialog should have opened — click 'Install' there to continue."
      echo "  Waiting for Command Line Tools install to finish (this can take a few minutes)..."
      WAIT_SECONDS=0
      MAX_WAIT_SECONDS=600  # 10 minutes
      until command -v git >/dev/null 2>&1; do
        sleep 5
        WAIT_SECONDS=$((WAIT_SECONDS + 5))
        if (( WAIT_SECONDS % 30 == 0 )); then
          echo "  Still waiting (${WAIT_SECONDS}s so far) — click 'Install' in the popup if you haven't yet."
        fi
        if (( WAIT_SECONDS >= MAX_WAIT_SECONDS )); then
          fail "Timed out waiting for Command Line Tools install after 10 minutes. Finish the install manually (or run 'xcode-select --install'), then re-run this script."
        fi
      done
    fi
  elif [[ "$OS" == "Linux" ]]; then
    if command -v apt-get >/dev/null 2>&1; then
      sudo apt-get update -y && sudo apt-get install -y git
    elif command -v dnf >/dev/null 2>&1; then
      sudo dnf install -y git
    elif command -v yum >/dev/null 2>&1; then
      sudo yum install -y git
    else
      fail "Could not auto-install git (no apt/dnf/yum found). Install git manually and re-run."
    fi
  fi
  command -v git >/dev/null 2>&1 || fail "git install did not complete. Install git manually and re-run."
  ok "git installed ($(git --version))"
fi

# ---------------------------------------------------------------------------
# 2. Node.js check — auto-install via nvm if missing, no manual steps needed
# ---------------------------------------------------------------------------
step "2/9  Checking Node.js"

node_works() {
  command -v node >/dev/null 2>&1 && [[ "$(node -e 'console.log(process.versions.node.split(".")[0])' 2>/dev/null)" -ge 18 ]]
}

if node_works; then
  ok "Node.js $(node --version) found"
else
  if command -v node >/dev/null 2>&1; then
    warn "Node.js found but too old ($(node --version)) — installing a current version via nvm."
  else
    warn "Node.js not found — installing via nvm (no Homebrew or sudo required)."
  fi

  export NVM_DIR="$HOME/.nvm"
  if [[ ! -s "$NVM_DIR/nvm.sh" ]]; then
    curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash \
      || fail "nvm install failed. Check your network connection and re-run."
  fi

  # nvm.sh is not written for bash strict mode (it references some variables
  # that may be unset, which triggers 'set -u' to abort the whole script).
  # Disable -e/-u only for the duration of sourcing + using nvm, then restore.
  set +eu
  # shellcheck disable=SC1091
  \. "$NVM_DIR/nvm.sh"
  nvm install 22
  NVM_INSTALL_STATUS=$?
  nvm use 22
  NVM_USE_STATUS=$?
  set -eu

  [[ "$NVM_INSTALL_STATUS" -eq 0 ]] || fail "Node install via nvm failed."
  [[ "$NVM_USE_STATUS" -eq 0 ]] || fail "Could not switch to the installed Node version."

  node_works || fail "Node.js still not usable after nvm install. Open a new terminal and run 'node --version' to debug."
  ok "Node.js $(node --version) installed via nvm"
  warn "This installed Node via nvm — open a NEW terminal afterward (or run: source ~/.nvm/nvm.sh) so 'node' stays on PATH in future sessions."
fi

# ---------------------------------------------------------------------------
# 3. Base folder on Desktop
# ---------------------------------------------------------------------------
step "3/9  Setting up base folder"

BASE_DIR="$HOME/Desktop/$BASE_NAME"
mkdir -p "$BASE_DIR"
ok "Base folder: $BASE_DIR"

# ---------------------------------------------------------------------------
# 4. Codex CLI install (npm, verified; fallback to official installer)
# ---------------------------------------------------------------------------
step "4/9  Installing Codex CLI"

codex_works() {
  command -v codex >/dev/null 2>&1 && codex --version >/dev/null 2>&1
}

if codex_works; then
  ok "Codex CLI already installed and runs ($(codex --version 2>/dev/null))"
else
  echo "  Trying npm install first (@openai/codex)..."
  npm install -g @openai/codex 2>&1 | tail -20 || true

  if codex_works; then
    ok "Codex CLI installed via npm ($(codex --version 2>/dev/null))"
  else
    warn "npm install did not produce a working Codex CLI (common on corporate/proxied npm"
    warn "registries — the platform-specific binary package can silently fail to download)."
    echo "  Falling back to OpenAI's official standalone installer..."
    curl -fsSL https://chatgpt.com/codex/install.sh | sh \
      || fail "Standalone installer failed. Check network/proxy settings, or see https://developers.openai.com/codex"

    for candidate in "$HOME/.local/bin" "$HOME/.codex/bin"; do
      [[ -d "$candidate" ]] && export PATH="$candidate:$PATH"
    done

    if codex_works; then
      ok "Codex CLI installed via standalone installer ($(codex --version 2>/dev/null))"
      warn "Open a NEW terminal (or re-source your shell profile) for 'codex' to be on PATH going forward."
    else
      fail "Codex still doesn't run. Open a new terminal and run 'codex --version' manually to debug."
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 5. Codex authentication
# ---------------------------------------------------------------------------
step "5/9  Checking Codex authentication"

if codex login status >/dev/null 2>&1; then
  ok "Codex CLI is already authenticated"
else
  echo ""
  echo "  Codex isn't signed in yet. This opens a browser to log in with your"
  echo "  ChatGPT account (Plus/Pro/Team — no extra cost), or you can set"
  echo "  OPENAI_API_KEY yourself beforehand for API billing instead."
  echo ""
  read -r -p "  Run 'codex login' now? [Y/n] " DO_LOGIN
  if [[ "${DO_LOGIN:-Y}" =~ ^[Yy]?$ ]]; then
    codex login || warn "Login did not complete. Run 'codex login' manually later."
  else
    warn "Skipping login. Run 'codex login' before using the bridge."
  fi
fi

# ---------------------------------------------------------------------------
# 6. Claude Code install (npm, verified; fallback to official installer)
# ---------------------------------------------------------------------------
step "6/9  Installing Claude Code"

claude_works() {
  command -v claude >/dev/null 2>&1 && claude --version >/dev/null 2>&1
}

if claude_works; then
  ok "Claude Code already installed and runs ($(claude --version 2>/dev/null))"
else
  echo "  Trying npm install first (@anthropic-ai/claude-code)..."
  npm install -g @anthropic-ai/claude-code 2>&1 | tail -20 || true

  if claude_works; then
    ok "Claude Code installed via npm ($(claude --version 2>/dev/null))"
  else
    warn "npm install did not produce a working Claude Code binary (same corporate-registry"
    warn "issue as Codex above — the native platform binary silently failed to download)."
    echo "  Falling back to Anthropic's official standalone installer..."
    curl -fsSL https://claude.ai/install.sh | sh \
      || fail "Standalone installer failed. Check network/proxy settings, or see https://code.claude.com/docs"

    for candidate in "$HOME/.local/bin"; do
      [[ -d "$candidate" ]] && export PATH="$candidate:$PATH"
    done

    if claude_works; then
      ok "Claude Code installed via standalone installer ($(claude --version 2>/dev/null))"
      warn "Open a NEW terminal (or re-source your shell profile) for 'claude' to be on PATH going forward."
    else
      fail "Claude Code still doesn't run. Open a new terminal and run 'claude --version' manually to debug."
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 7. Copy codex-bridge-mcp into base folder, install deps
# ---------------------------------------------------------------------------
step "7/9  Setting up codex-bridge-mcp server"

BRIDGE_DIR="$BASE_DIR/codex-bridge-mcp"
if [[ -d "$BRIDGE_DIR" ]]; then
  warn "$BRIDGE_DIR already exists — overwriting src/ and package.json with this repo's version."
fi
mkdir -p "$BRIDGE_DIR"
cp -R "$SCRIPT_DIR/codex-bridge-mcp/src" "$BRIDGE_DIR/"
cp "$SCRIPT_DIR/codex-bridge-mcp/package.json" "$BRIDGE_DIR/"
ok "Copied codex-bridge-mcp into $BRIDGE_DIR"

cd "$BRIDGE_DIR"
npm install --no-fund --no-audit || fail "npm install failed in $BRIDGE_DIR"
node --check src/index.js || fail "src/index.js failed syntax check."
ok "Dependencies installed and server code verified"

# ---------------------------------------------------------------------------
# 8. Register with Claude Code for a target repo
# ---------------------------------------------------------------------------
step "8/9  Registering with Claude Code"

if [[ -z "$TARGET_REPO" ]]; then
  echo ""
  echo "  Which project repo should this default to working in?"
  echo "  (Every tool call can also override this per-call — this is just the default."
  echo "   You can register additional repos later by re-running: claude mcp add ...)"
  read -r -p "  Path to your project repo [default: $BASE_DIR]: " TARGET_REPO
  TARGET_REPO="${TARGET_REPO:-$BASE_DIR}"
fi

TARGET_REPO="${TARGET_REPO/#\~/$HOME}"
if [[ ! -d "$TARGET_REPO" ]]; then
  warn "Directory '$TARGET_REPO' doesn't exist yet. Creating it."
  mkdir -p "$TARGET_REPO"
fi
if [[ ! -d "$TARGET_REPO/.git" ]]; then
  warn "'$TARGET_REPO' is not a git repo yet. codex_implement/codex_revert/codex_diff rely on git —"
  warn "run 'git init' (and an initial commit) there before using codex_implement on it."
fi
TARGET_REPO="$(cd "$TARGET_REPO" && pwd)"
ok "Target repo: $TARGET_REPO"

SERVER_ENTRY="$BRIDGE_DIR/src/index.js"

if command -v claude >/dev/null 2>&1; then
  ORIG_DIR="$(pwd)"
  cd "$TARGET_REPO"
  claude mcp remove codex-bridge >/dev/null 2>&1 || true
  claude mcp add codex-bridge \
    --env "CODEX_BRIDGE_REPO_DIR=$TARGET_REPO" \
    -- node "$SERVER_ENTRY" \
    && ok "Registered 'codex-bridge' with Claude Code for $TARGET_REPO" \
    || warn "'claude mcp add' failed — see manual config below."
  cd "$ORIG_DIR"
else
  warn "Claude Code CLI not found on PATH yet (open a new terminal if you just installed it)."
  echo ""
  echo "  Once 'claude' is on PATH, run this from inside $TARGET_REPO:"
  echo ""
  echo "  claude mcp add codex-bridge \\"
  echo "    --env \"CODEX_BRIDGE_REPO_DIR=$TARGET_REPO\" \\"
  echo "    -- node \"$SERVER_ENTRY\""
  echo ""
fi

# ---------------------------------------------------------------------------
# 9. Smoke test
# ---------------------------------------------------------------------------
step "9/9  Smoke test"

if codex login status >/dev/null 2>&1; then
  read -r -p "  Run a live 'codex exec' test now? Uses a small amount of your quota. [Y/n] " DO_TEST
  if [[ "${DO_TEST:-Y}" =~ ^[Yy]?$ ]]; then
    echo "  Running: codex exec \"reply with exactly: codex bridge ready\""
    echo "  --- output ---"
    if (cd "$TARGET_REPO" && codex exec --skip-git-repo-check "reply with exactly: codex bridge ready"); then
      echo "  --- end output ---"
      ok "Codex exec works end-to-end"
    else
      EXIT_CODE=$?
      echo "  --- end output ---"
      warn "codex exec exited with code $EXIT_CODE. See output above."
    fi
  fi
else
  warn "Skipping smoke test — Codex isn't authenticated yet. Run 'codex login' first."
fi

# ---------------------------------------------------------------------------
echo ""
echo -e "${BOLD}Setup summary${RESET}"
echo "  Base folder:     $BASE_DIR"
echo "  Codex CLI:       $(command -v codex >/dev/null 2>&1 && echo installed || echo 'NOT installed')"
echo "  Claude Code:     $(command -v claude >/dev/null 2>&1 && echo installed || echo 'NOT installed')"
echo "  Bridge server:   $SERVER_ENTRY"
echo "  Target repo:     $TARGET_REPO"
echo ""
echo "Next steps:"
echo "  1. If Codex or Claude Code were just installed via the fallback installer,"
echo "     open a NEW terminal so PATH changes take effect."
echo "  2. cd \"$TARGET_REPO\" && claude"
echo "  3. Inside Claude Code, run /mcp to confirm 'codex-bridge' shows as connected."
echo ""
echo "Note: enterprise-managed Codex accounts may show a warning like"
echo "'approval_policy ... falling back to required value OnRequest'. This does not"
echo "block ordinary in-workspace file edits under --sandbox workspace-write — only"
echo "riskier actions (network calls, work outside the repo) may hit a real approval"
echo "wall, which codex_implement has no way to answer since it runs non-interactively."
echo ""
echo "To register additional project repos later, re-run from inside that repo:"
echo "  claude mcp add codex-bridge --env \"CODEX_BRIDGE_REPO_DIR=\$(pwd)\" -- node \"$SERVER_ENTRY\""
echo ""
echo "Working on multiple projects at once: open one terminal tab per project,"
echo "cd into each and run 'claude' there. Each tab is fully independent — they"
echo "can all run codex_implement at the same time with no conflicts, as long as"
echo "each project has been registered once with the command above. See README.md"
echo "-> 'Working on multiple projects at once' for details."
