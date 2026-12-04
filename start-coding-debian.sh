#!/usr/bin/env bash
#
# Debian PC coding server: serves Qwen3-Coder-30B-A3B to OpenCode on this
# same machine. Leave this terminal open while you work; Ctrl+C stops it.
# OpenCode points at http://127.0.0.1:8080/v1 (written by setup-debian.sh).
#
# The model is a 30B MoE with ~3B active per token at UD-Q3_K_XL
# (13.8GB), fully on the GPU (-ngl 99, nothing offloaded): weights 13.8GB
# + q8_0 KV cache ~1.5GB at 32K context + buffers is the whole 16GB card,
# so close anything else holding VRAM (a game, a browser with hardware
# acceleration) before long sessions. If the load ever fails with a
# Vulkan out-of-memory error, drop to the smaller quant:
#   QUANT=UD-IQ3_XXS ./start-coding-debian.sh        (12.9GB)
# For maximum quality instead of full-GPU fit, Q4_K_M (18.6GB) plus CPU
# expert offload also works but risks the 50 tok/s line:
#   QUANT=Q4_K_M EXTRA_ARGS="--n-cpu-moe 48" ./start-coding-debian.sh
#
# Overrides (environment variables):
#   MODEL_REPO   default unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF
#   QUANT        default UD-Q3_K_XL
#   MODEL_ALIAS  default qwen3-coder-30b
#   CTX          default 32768
#   EXTRA_ARGS   extra llama-server flags, appended last

set -uf -o pipefail

INSTALL_ROOT="${INSTALL_ROOT:-$HOME/.local/share/local-agent}"
SERVER_EXE="$INSTALL_ROOT/llama.cpp/build/bin/llama-server"
MODEL_REPO="${MODEL_REPO:-unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF}"
QUANT="${QUANT:-UD-Q3_K_XL}"
MODEL_ALIAS="${MODEL_ALIAS:-qwen3-coder-30b}"
CTX="${CTX:-32768}"
PORT=8080

if [ ! -x "$SERVER_EXE" ]; then
  printf 'llama-server not found. Run setup-debian.sh first.\n' >&2
  exit 1
fi

HEALTH="$(curl -s -m 2 "http://127.0.0.1:$PORT/health" || true)"
case "$HEALTH" in
  *'"status":"ok"'*|*'"status": "ok"'*)
    printf 'Coding server already running on port %s.\n' "$PORT"
    exit 0
    ;;
esac

# Optional speed flags, probed against this build's --help (same approach
# as the Windows start scripts): n-gram speculative decoding drafts tokens
# from patterns already in the context and verifies them in batches, worth
# roughly 1.3-1.8x on code generation, and needs no second model.
EXTRA=()
HELP_TEXT="$("$SERVER_EXE" --help 2>&1 || true)"
case "$HELP_TEXT" in
  *ngram-mod*)
    # shellcheck disable=SC2206
    EXTRA+=(--spec-type ngram-mod)
    printf 'Speculative decoding: on (ngram, no draft model)\n'
    ;;
esac
if [ -n "${EXTRA_ARGS:-}" ]; then
  # Intentional word splitting: EXTRA_ARGS is a flag list.
  # shellcheck disable=SC2206
  EXTRA+=($EXTRA_ARGS)
fi

printf 'Starting Debian coding server on http://127.0.0.1:%s/v1\n' "$PORT"
printf 'Model: %s:%s (alias %s, context %s)\n' "$MODEL_REPO" "$QUANT" "$MODEL_ALIAS" "$CTX"
printf 'Leave this terminal open. Ctrl+C stops the server.\n\n'

exec "$SERVER_EXE" \
  -hf "$MODEL_REPO:$QUANT" \
  --alias "$MODEL_ALIAS" \
  --host 127.0.0.1 --port "$PORT" \
  -c "$CTX" --jinja \
  -ngl 99 \
  -fa on \
  -ub 1024 \
  --cache-type-k q8_0 --cache-type-v q8_0 --no-mmproj --parallel 1 \
  --repeat-penalty 1.05 \
  "${EXTRA[@]}"
