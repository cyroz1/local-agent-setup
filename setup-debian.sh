#!/usr/bin/env bash
#
# All-in-one setup for the Debian PC: this machine is both the compute box
# and the frontend. It:
#   1. Checks the system (Debian, AMD GPU, disk space).
#   2. Installs the build tools and Vulkan stack via apt (sudo, once).
#   3. Builds llama.cpp from source with the Vulkan backend into
#      ~/.local/share/local-agent/llama.cpp (Debian ships no llama.cpp
#      package; the Vulkan build is the reliable path on AMD consumer
#      cards, same call as the Windows setup in this repo).
#   4. Installs OpenCode from the standalone GitHub release zip.
#   5. Prefetches the coding model and smoke-tests it, printing the
#      measured generation speed from the server's own timings.
#   6. Writes ~/.config/opencode/opencode.json pointing at the local
#      server, installs the web-search MCP, the computer-use MCP (a plugin:
#      same tools as the Windows bridge, Linux hands and eyes, and it
#      starts the UI-TARS vision server itself when the card is free),
#      and the Debian global AGENTS.md, and warms up the Playwright MCP.
#
# The model: Qwen3-Coder-30B-A3B-Instruct (unsloth UD-Q3_K_XL, 13.8GB).
# It is a 30B MoE with only ~3B active per token, which is what makes it
# fast: measured 117 tok/s single-stream on a 7900 XTX at the larger
# Q4_K_M quant (llm-benchmark.de, llama.cpp), and the 7900 GRE has about
# 60% of that card's memory bandwidth, so expect roughly 65-80 tok/s.
# The dense models that score higher on paper (Qwen3.8-27B, Devstral
# Small 2) cannot clear 50 tok/s on this card; the bigger MoE coders
# (Qwen3.6-35B-A3B at Q4) do not fit 16GB without CPU expert offload,
# which puts the 50 tok/s line at risk. This one fits entirely in VRAM:
# 13.8GB weights + ~1.5GB q8_0 KV cache at 32K context + buffers.
#
# The server binds 127.0.0.1 only, so there is no API key and no firewall
# step. If you later want the Mac to use this box as its server, that is
# the split setup's job (setup-pc-server.ps1 + setup-mac-frontend.sh).
#
# Usage:
#   ./setup-debian.sh
# Re-running is safe: every step skips work that is already done.
# The build step takes a while; the script suggests tmux and re-runs
# itself inside one when it can, so a closed terminal cannot kill it.
#
# Overrides (environment variables):
#   MODEL_REPO   default unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF:UD-Q3_K_XL
#   MODEL_ALIAS  default qwen3-coder-30b
#   INSTALL_ROOT default ~/.local/share/local-agent

set -uf -o pipefail

MODEL_REPO="${MODEL_REPO:-unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF:UD-Q3_K_XL}"
MODEL_ALIAS="${MODEL_ALIAS:-qwen3-coder-30b}"
INSTALL_ROOT="${INSTALL_ROOT:-$HOME/.local/share/local-agent}"
PORT=8080
CTX=32768

LLAMA_DIR="$INSTALL_ROOT/llama.cpp"
SERVER_EXE="$LLAMA_DIR/build/bin/llama-server"
LOG_DIR="$INSTALL_ROOT/logs"
mkdir -p "$INSTALL_ROOT" "$LOG_DIR"
LOG_FILE="$LOG_DIR/setup-debian-$(date +%Y%m%d-%H%M%S).log"

step() { printf '\n=== %s ===\n' "$1"; }
note() { printf '  %s\n' "$1"; }
warn() { printf '  WARNING: %s\n' "$1"; }
die()  { printf '\nSETUP STOPPED: %s\n' "$1" >&2; printf 'Log: %s\n' "$LOG_FILE" >&2; exit 1; }

# Survive a closed terminal: the llama.cpp build is the long step. If we
# are in a real terminal with tmux available, re-run inside a session.
# No terminal (piped, IDE, agent) means run in place and say so.
if [ -z "${TMUX:-}" ] && [ -z "${LOCAL_AGENT_SETUP_IN_TMUX:-}" ] && command -v tmux >/dev/null 2>&1; then
  if [ -t 0 ] && [ -e /dev/tty ]; then
    printf 'Re-running inside tmux (session: local-agent-setup) so a closed terminal cannot kill the build.\n'
    LOCAL_AGENT_SETUP_IN_TMUX=1 exec tmux new-session -s local-agent-setup \
      "bash '$0' $*; echo; echo 'Setup shell finished. Log: $LOG_FILE'; read -r -p 'Press Enter to close. ' _"
  else
    printf 'NOTE: no interactive terminal for tmux; running in place. Log: %s\n' "$LOG_FILE"
  fi
fi

exec > >(tee -a "$LOG_FILE") 2>&1

step "System check"
if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  note "OS: ${PRETTY_NAME:-unknown}"
  case "${ID:-}" in
    debian) : ;;
    *) warn "This script targets Debian (the repo's Forky PC). Detected '${ID:-unknown}'; continuing, but apt package names may differ." ;;
  esac
fi
if command -v lspci >/dev/null 2>&1; then
  GPU_LINE="$(lspci | grep -iE 'vga|3d|display' | head -n 3 || true)"
  note "GPU(s): ${GPU_LINE:-none detected}"
fi
FREE_GB="$(df -BG --output=avail "$INSTALL_ROOT" | tail -n 1 | tr -dc '0-9')"
note "Free space on the install volume: ${FREE_GB}GB"
[ "${FREE_GB:-0}" -ge 30 ] || warn "Under 30GB free. The model is ~14GB and the llama.cpp build tree takes several GB more."
RAM_GB="$(awk '/MemTotal/ { printf "%d", $2/1024/1024 }' /proc/meminfo)"
note "System RAM: ${RAM_GB}GB"

step "Packages (apt, sudo)"
command -v sudo >/dev/null 2>&1 || die "sudo not found. Install it (as root: apt install sudo) and re-run."
sudo -v || die "sudo authentication failed."
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq || die "apt-get update failed."
# Core build set: one guarded line each, so a package with no candidate
# in this release is skipped with a note instead of killing the run.
apt_install() {
  local pkg="$1" required="${2:-required}"
  if sudo apt-get install -y -qq --no-install-recommends "$pkg" >/dev/null 2>&1; then
    note "apt: $pkg ok"
  elif [ "$required" = "required" ]; then
    die "apt could not install $pkg, which this setup needs."
  else
    warn "apt: $pkg has no candidate here, skipped (optional)."
  fi
}
apt_install build-essential
apt_install cmake
apt_install git
apt_install curl
apt_install unzip
apt_install pkg-config
apt_install libcurl4-openssl-dev
apt_install libvulkan-dev
apt_install mesa-vulkan-drivers
apt_install python3
apt_install glslc optional
apt_install glslang-tools optional
apt_install vulkan-tools optional
# Computer-use plugin pieces (guarded: the coding setup works without
# them, the computer_* tools just report what is missing).
apt_install spectacle optional
apt_install ydotool optional
apt_install python3-pil optional
if command -v vulkaninfo >/dev/null 2>&1; then
  VK_GPU="$(vulkaninfo --summary 2>/dev/null | grep -i 'deviceName' | head -n 1 | sed 's/^ *//' || true)"
  note "Vulkan device: ${VK_GPU:-not reported}"
fi

step "llama.cpp (Vulkan build from source)"
if [ -x "$SERVER_EXE" ] && [ -d "$LLAMA_DIR/.git" ]; then
  note "Existing build found; updating the source and rebuilding if needed."
  git -C "$LLAMA_DIR" pull --ff-only >/dev/null 2>&1 || warn "git pull failed; building the source already on disk."
elif [ -d "$LLAMA_DIR/.git" ]; then
  git -C "$LLAMA_DIR" pull --ff-only >/dev/null 2>&1 || true
else
  git clone --depth 1 https://github.com/ggml-org/llama.cpp "$LLAMA_DIR" || die "llama.cpp clone failed."
fi
cmake -S "$LLAMA_DIR" -B "$LLAMA_DIR/build" -DGGML_VULKAN=ON -DLLAMA_CURL=ON -DCMAKE_BUILD_TYPE=Release >/dev/null \
  || die "llama.cpp cmake configure failed. See $LOG_FILE"
cmake --build "$LLAMA_DIR/build" -j "$(nproc)" --target llama-server llama-cli >/dev/null \
  || die "llama.cpp build failed. See $LOG_FILE"
[ -x "$SERVER_EXE" ] || die "llama-server missing after the build."
note "llama.cpp: $("$SERVER_EXE" --version 2>&1 | head -n 1)"

step "OpenCode"
if ! command -v opencode >/dev/null 2>&1; then
  note "Installing OpenCode from the standalone GitHub release zip."
  note "(Not npm: npm blocks opencode's postinstall, which fetches the real binary.)"
  OC_JSON="$(curl -s -m 20 -H 'User-Agent: local-agent-setup' https://api.github.com/repos/anomalyco/opencode/releases/latest || true)"
  OC_URL="$(printf '%s' "$OC_JSON" | grep -oE 'https://[^"]+/opencode-linux-x64\.zip' | head -n 1 || true)"
  [ -n "$OC_URL" ] || die "Could not find opencode-linux-x64.zip on the latest OpenCode release."
  mkdir -p "$HOME/.local/bin"
  OC_TMP="$(mktemp -d)"
  curl -fL -o "$OC_TMP/opencode.zip" "$OC_URL" || die "OpenCode download failed."
  unzip -o -q "$OC_TMP/opencode.zip" -d "$OC_TMP/extract" || die "OpenCode unzip failed."
  OC_BIN="$(find "$OC_TMP/extract" -name opencode -type f | head -n 1)"
  [ -n "$OC_BIN" ] || die "opencode binary not found inside the release zip."
  install -m 755 "$OC_BIN" "$HOME/.local/bin/opencode"
  rm -rf "$OC_TMP"
  export PATH="$HOME/.local/bin:$PATH"
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) : ;;
    *) warn "~/.local/bin is not on your PATH for new shells. Add this to ~/.bashrc: export PATH=\"\$HOME/.local/bin:\$PATH\"" ;;
  esac
fi
note "opencode: $(opencode --version)"

step "Model prefetch and smoke test (localhost only, no key)"
SMOKE_LOG="$LOG_DIR/debian-server-first-run.log"
note "Starting llama-server to download the model (~14GB, first run only)..."
"$SERVER_EXE" \
  -hf "$MODEL_REPO" \
  --alias "$MODEL_ALIAS" \
  --host 127.0.0.1 --port "$PORT" \
  -c "$CTX" --jinja \
  -ngl 99 \
  -fa on \
  -ub 1024 \
  --cache-type-k q8_0 --cache-type-v q8_0 --no-mmproj --parallel 1 \
  --repeat-penalty 1.05 \
  >"$SMOKE_LOG" 2>&1 &
SMOKE_PID=$!
cleanup_smoke() { kill "$SMOKE_PID" >/dev/null 2>&1 || true; }
trap cleanup_smoke EXIT
HEALTHY=0
DEADLINE=$(( $(date +%s) + 5400 ))
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  if ! kill -0 "$SMOKE_PID" >/dev/null 2>&1; then
    die "llama-server exited early during the smoke test. See $SMOKE_LOG"
  fi
  HEALTH="$(curl -s -m 3 "http://127.0.0.1:$PORT/health" || true)"
  case "$HEALTH" in
    *'"status":"ok"'*|*'"status": "ok"'*) HEALTHY=1; break ;;
  esac
  sleep 5
done
[ "$HEALTHY" = "1" ] || die "Server did not become healthy within 90 minutes. See $SMOKE_LOG"
RESP="$(curl -s -m 600 -X POST "http://127.0.0.1:$PORT/v1/chat/completions" \
  -H 'Content-Type: application/json' \
  -d "{\"model\":\"$MODEL_ALIAS\",\"messages\":[{\"role\":\"user\",\"content\":\"Write a Python function that returns the nth Fibonacci number, then a second one that reverses a string. Code only, no explanation.\"}],\"max_tokens\":256}" || true)"
[ -n "$RESP" ] || die "Smoke test request failed. See $SMOKE_LOG"
printf '%s' "$RESP" | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
    t = d.get("timings", {})
    gen = t.get("predicted_per_second", 0.0)
    pp = t.get("prompt_per_second", 0.0)
    print(f"  Model replied: {d[\"choices\"][0][\"message\"][\"content\"][:80]!r}")
    print(f"  Measured generation speed: {gen:.1f} tok/s (prompt processing {pp:.0f} tok/s)")
    if gen and gen < 50:
        print("  WARNING: under the 50 tok/s target on this machine. Check the server log;")
        print("  the usual cause is VRAM pressure from the desktop or another app on the card.")
except Exception as e:
    print(f"  Could not parse the smoke test response: {e}")
'
cleanup_smoke
trap - EXIT
note "Smoke-test server stopped."

step "OpenCode config (local provider + browser and web-search MCP servers)"
CONFIG_DIR="$HOME/.config/opencode"
CONFIG_PATH="$CONFIG_DIR/opencode.json"
mkdir -p "$CONFIG_DIR"
if [ -f "$CONFIG_PATH" ]; then
  BACKUP="$CONFIG_PATH.bak-$(date +%Y%m%d-%H%M%S)"
  cp "$CONFIG_PATH" "$BACKUP"
  note "Existing opencode.json backed up to $BACKUP"
fi
WEB_SEARCH_DIR="$CONFIG_DIR/mcp"
WEB_SEARCH_PATH="$WEB_SEARCH_DIR/web-search-mcp.py"
mkdir -p "$WEB_SEARCH_DIR"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$SCRIPT_DIR/web-search-mcp.py" ]; then
  cp "$SCRIPT_DIR/web-search-mcp.py" "$WEB_SEARCH_PATH"
else
  curl -fL -H 'User-Agent: local-agent-setup' \
    'https://raw.githubusercontent.com/cyroz1/local-agent-setup/main/web-search-mcp.py' \
    -o "$WEB_SEARCH_PATH" || die "Could not install the web-search MCP bridge."
fi
chmod 644 "$WEB_SEARCH_PATH"
COMPUTER_USE_PATH="$WEB_SEARCH_DIR/computer-use-mcp.py"
if [ -f "$SCRIPT_DIR/computer-use-mcp-linux.py" ]; then
  cp "$SCRIPT_DIR/computer-use-mcp-linux.py" "$COMPUTER_USE_PATH"
else
  curl -fL -H 'User-Agent: local-agent-setup' \
    'https://raw.githubusercontent.com/cyroz1/local-agent-setup/main/computer-use-mcp-linux.py' \
    -o "$COMPUTER_USE_PATH" || die "Could not install the computer-use MCP bridge."
fi
chmod 644 "$COMPUTER_USE_PATH"
cat > "$CONFIG_PATH" <<JSON
{
  "\$schema": "https://opencode.ai/config.json",
  "autoupdate": false,
  "model": "llama.cpp/$MODEL_ALIAS",
  "small_model": "llama.cpp/$MODEL_ALIAS",
  "enabled_providers": ["llama.cpp", "opencode"],
  "provider": {
    "llama.cpp": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Debian PC llama.cpp (local)",
      "options": {
        "baseURL": "http://127.0.0.1:$PORT/v1"
      },
      "models": {
        "$MODEL_ALIAS": {
          "name": "Qwen3-Coder 30B-A3B (on this PC)",
          "limit": { "context": $CTX, "output": 8192 },
          "options": { "temperature": 0.7, "topP": 0.8, "topK": 20 }
        }
      }
    }
  },
  "mcp": {
    "playwright": {
      "type": "local",
      "command": ["npx", "-y", "@playwright/mcp@latest"],
      "enabled": true
    },
    "web-search": {
      "type": "local",
      "command": ["python3", "$WEB_SEARCH_PATH"],
      "enabled": true
    },
    "computer-use": {
      "type": "local",
      "command": ["python3", "$COMPUTER_USE_PATH"],
      "enabled": true
    }
  }
}
JSON
note "Wrote $CONFIG_PATH"

step "OpenCode global instructions (AGENTS.md)"
if [ -f "$SCRIPT_DIR/global-agents-debian.md" ]; then
  if [ -f "$CONFIG_DIR/AGENTS.md" ]; then
    cp "$CONFIG_DIR/AGENTS.md" "$CONFIG_DIR/AGENTS.md.bak-$(date +%Y%m%d-%H%M%S)"
    note "Existing AGENTS.md backed up."
  fi
  cp "$SCRIPT_DIR/global-agents-debian.md" "$CONFIG_DIR/AGENTS.md"
  note "Wrote $CONFIG_DIR/AGENTS.md"
else
  warn "global-agents-debian.md not found next to this script; skipping global instructions."
fi

step "Warming up the MCP servers"
if command -v npx >/dev/null 2>&1; then
  if npx -y "@playwright/mcp@latest" --version >/dev/null 2>&1; then
    note "@playwright/mcp ready."
  else
    warn "Playwright MCP warm-up failed. It will retry on first use inside OpenCode."
  fi
  if npx -y playwright@latest install chromium >/dev/null 2>&1; then
    note "Playwright Chromium installed."
  else
    warn "Playwright Chromium install failed. Browser tasks will be limited until it succeeds."
  fi
else
  warn "npx not found (no Node.js). The Playwright MCP needs Node; install nodejs/npm and it will work on first use."
fi

step "Done"
printf '\nDebian local agent setup is done.\n'
printf 'Start the model server any time with:\n'
printf '  ./start-coding-debian.sh    (leave the terminal open, Ctrl+C stops it)\n'
printf 'Then in your project folder:\n'
printf '  opencode\n'
printf 'Computer use is registered as a plugin (the computer_* tools): the\n'
printf 'direct input tools work any time; the vision tools start the UI-TARS\n'
printf 'server themselves, but only while the coding server is stopped, since\n'
printf 'the coder holds the card. If input calls report a ydotoold error, run\n'
printf 'once: sudo usermod -aG input $USER, then log back in.\n'
printf '\nFull log: %s\n' "$LOG_FILE"
