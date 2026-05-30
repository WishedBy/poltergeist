#!/usr/bin/env bash
# run.sh — Start llama-server with backend-aware defaults.
#
# Reads the installed backend from vendor/llama.cpp/.backend (written by
# install-context.sh) and applies suitable flags. Env vars override defaults.
#
# Env:
#   PORT      (default 8080)
#   CTX_SIZE  (default 8192)
#   THREADS   (default: llama-server picks)
#   NGL       (default: 99 for gpu backends, unused on cpu)
#   MODEL     (override model path)

set -euo pipefail

CALLER="${SUDO_USER:-$(whoami)}"
CALLER_HOME=$(getent passwd "$CALLER" | cut -d: -f6)
POLTERGEIST_HOME="${POLTERGEIST_HOME:-$CALLER_HOME/.poltergeist}"
LLAMA_DIR="$POLTERGEIST_HOME/llama.cpp"
MODELS_DIR="$POLTERGEIST_HOME/models"

MODEL="${MODEL:-$MODELS_DIR/qwen2.5-coder-14b-instruct-q4_k_m.gguf}"
PORT="${PORT:-8080}"
CTX_SIZE="${CTX_SIZE:-8192}"

SERVER="$LLAMA_DIR/llama-server"
[[ -x "$SERVER" ]] || { echo "llama-server not found at $SERVER. Run src/install-context.sh first." >&2; exit 1; }
[[ -f "$MODEL"  ]] || { echo "Model not found: $MODEL" >&2; exit 1; }

backend="cpu"
[[ -f "$LLAMA_DIR/.backend" ]] && backend=$(cat "$LLAMA_DIR/.backend")

args=(-m "$MODEL" --port "$PORT" --ctx-size "$CTX_SIZE")
case "$backend" in
  cuda|rocm|vulkan) args+=(-ngl "${NGL:-99}" --flash-attn) ;;
esac
[[ -n "${THREADS:-}" ]] && args+=(-t "$THREADS")

echo "Starting llama-server (backend=$backend, port=$PORT, ctx=$CTX_SIZE)"
exec "$SERVER" "${args[@]}"
