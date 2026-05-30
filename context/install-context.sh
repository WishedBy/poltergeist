#!/usr/bin/env bash
# install-context.sh — Set up llama.cpp and a default model for poltergeist.
#
# Detects an available backend on the host (cuda / rocm / vulkan / cpu),
# uses a prebuilt llama.cpp release when one exists for that backend, and
# falls back to a source build otherwise. Prompts before installing any
# system packages; pass -y to auto-accept.
#
# Usage:
#   ./src/install-context.sh           # interactive
#   ./src/install-context.sh -y        # non-interactive, auto-yes
#   BACKEND=cpu ./src/install-context.sh
#
# Idempotent: re-running with the same latest tag is a no-op; re-running
# after upstream releases a new tag will reinstall.

set -euo pipefail

# --- Config ----------------------------------------------------------------
# Resolve paths from the calling user, not the effective one — so `sudo` doesn't
# point everything at /root.
CALLER="${SUDO_USER:-$(whoami)}"
CALLER_HOME=$(getent passwd "$CALLER" | cut -d: -f6)
POLTERGEIST_HOME="${POLTERGEIST_HOME:-$CALLER_HOME/.poltergeist}"
MODELS_DIR="${MODELS_DIR:-$POLTERGEIST_HOME/models}"
LLAMA_DIR="$POLTERGEIST_HOME/llama.cpp"
LLAMA_SRC_DIR="$POLTERGEIST_HOME/llama.cpp-src"
VERSION_FILE="$LLAMA_DIR/.version"
BACKEND_FILE="$LLAMA_DIR/.backend"

# Default model: Qwen 2.5 Coder 14B Instruct, Q4_K_M.
# Code-leaning but Instruct-tuned, usable as a general assistant.
# Swap to Qwen2.5-14B-Instruct-GGUF if you want stronger general / weaker code.
MODEL_REPO="Qwen/Qwen2.5-Coder-14B-Instruct-GGUF"
MODEL_FILE="qwen2.5-coder-14b-instruct-q4_k_m.gguf"
MODEL_URL="https://huggingface.co/${MODEL_REPO}/resolve/main/${MODEL_FILE}"
MODEL_SIZE_NOTE="~9GB"

LLAMA_REPO="ggml-org/llama.cpp"
LLAMA_RELEASES_API="https://api.github.com/repos/${LLAMA_REPO}/releases/latest"
RELEASE_JSON="/tmp/poltergeist-llama-release.json"

# Backend → substring matched against asset names in the release JSON.
# Not interpolated into a URL; we match the real names upstream publishes.
declare -A PREBUILT_FRAGMENT=(
  [cpu]="bin-ubuntu-x64.tar.gz"
  [vulkan]="bin-ubuntu-vulkan-x64.tar.gz"
  [rocm]="bin-ubuntu-rocm-"
)

ASSUME_YES=0

# --- Args ------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes) ASSUME_YES=1; shift ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) printf 'Unknown flag: %s\n' "$1" >&2; exit 2 ;;
  esac
done

# --- Output helpers --------------------------------------------------------
log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[err]\033[0m  %s\n' "$*" >&2; }

# Returns 0 if user agreed (or -y), 1 if declined or no TTY for prompt.
confirm() {
  if [[ $ASSUME_YES -eq 1 ]]; then return 0; fi
  if [[ ! -t 0 ]]; then
    warn "No TTY for prompt and -y not set; treating as 'no'."
    return 1
  fi
  local reply
  read -r -p "$1 [y/N] " reply
  [[ "$reply" =~ ^[Yy]$ ]]
}

apt_install() {
  # apt_install <pkg> [<pkg>...] — caller is expected to have confirmed.
  sudo apt-get update -qq
  sudo apt-get install -y -qq "$@"
}

# --- Base deps -------------------------------------------------------------
ensure_base_deps() {
  local missing=()
  command -v curl >/dev/null 2>&1 || missing+=(curl)
  command -v tar  >/dev/null 2>&1 || missing+=(tar)
  dpkg -s ca-certificates >/dev/null 2>&1 || missing+=(ca-certificates)
  [[ ${#missing[@]} -eq 0 ]] && return 0

  log "Missing base packages: ${missing[*]}"
  note "Needed to download and extract llama.cpp / model."
  if confirm "Install via apt?"; then
    apt_install "${missing[@]}"
  else
    err "Cannot continue. Install with: sudo apt-get install ${missing[*]}"
    exit 1
  fi
}

# --- Backend detection -----------------------------------------------------
# Echoes one of: cpu | vulkan | rocm | cuda
detect_backend() {
  if [[ -n "${BACKEND:-}" ]]; then
    echo "$BACKEND"; return
  fi

  if command -v nvidia-smi >/dev/null 2>&1 \
       && nvidia-smi -L 2>/dev/null | grep -q '^GPU'; then
    echo cuda; return
  fi

  if [[ -e /dev/kfd ]] \
       && command -v rocminfo >/dev/null 2>&1 \
       && rocminfo >/dev/null 2>&1; then
    echo rocm; return
  fi

  # Vulkan: only count it if there's a real GPU device, not just llvmpipe.
  if [[ -e /dev/dri ]] && command -v vulkaninfo >/dev/null 2>&1; then
    if vulkaninfo --summary 2>/dev/null \
         | grep -E '^\s*deviceName' \
         | grep -qiv -e llvmpipe -e lavapipe; then
      echo vulkan; return
    fi
  fi

  echo cpu
}

# --- Release lookup --------------------------------------------------------
fetch_release_json() {
  curl -fsSL "$LLAMA_RELEASES_API" -o "$RELEASE_JSON"
}

latest_tag() {
  grep -oE '"tag_name": *"[^"]+"' "$RELEASE_JSON" \
    | head -1 | sed -E 's/.*"([^"]+)"/\1/'
}

# Echoes a download URL, or empty if no asset matches.
find_prebuilt_url() {
  local fragment="$1"
  # `|| true` so a no-match doesn't trip set -e via pipefail.
  grep -oE '"browser_download_url": *"[^"]+"' "$RELEASE_JSON" \
    | grep -E "${fragment}" \
    | tail -1 \
    | sed -E 's/.*"([^"]+)"/\1/' || true
}

# --- Backend runtime deps (prebuilt path) ----------------------------------
ensure_runtime_deps() {
  local backend="$1"
  case "$backend" in
    cpu)
      dpkg -s libgomp1 >/dev/null 2>&1 && return 0
      log "CPU prebuilt needs: libgomp1 (OpenMP runtime)"
      if confirm "Install via apt?"; then
        apt_install libgomp1
      else
        err "Cannot use CPU prebuilt without libgomp1."
        return 1
      fi
      ;;
    vulkan)
      dpkg -s libvulkan1 >/dev/null 2>&1 && return 0
      log "Vulkan prebuilt needs: libvulkan1"
      if confirm "Install via apt?"; then
        apt_install libvulkan1
      else
        err "Cannot use Vulkan prebuilt without libvulkan1."
        return 1
      fi
      ;;
    rocm)
      # ROCm runtime is outside the Ubuntu archive; we don't try to install it.
      if [[ -d /opt/rocm ]] || command -v rocminfo >/dev/null 2>&1; then
        return 0
      fi
      err "ROCm runtime not found. Install AMD ROCm matching the prebuilt's version, then re-run."
      return 1
      ;;
    *)
      err "ensure_runtime_deps: unknown backend $backend"
      return 1
      ;;
  esac
}

# --- Prebuilt path ---------------------------------------------------------
# Returns 0 on success, 1 if no prebuilt is available for this backend.
install_prebuilt() {
  local backend="$1"
  local tag="$2"
  local fragment="${PREBUILT_FRAGMENT[$backend]:-}"
  [[ -z "$fragment" ]] && return 1

  local url
  url=$(find_prebuilt_url "$fragment")
  if [[ -z "$url" ]]; then
    warn "No prebuilt asset matched fragment '$fragment' in the latest release."
    return 1
  fi

  ensure_runtime_deps "$backend" || return 1

  local archive="$POLTERGEIST_HOME/llama-${tag}-${backend}.tar.gz"
  if [[ -f "$archive" ]]; then
    log "Archive already downloaded: $archive"
  else
    log "Downloading prebuilt llama.cpp ($backend)"
    note "$url"
    curl -fL --progress-bar -o "$archive" "$url"
  fi

  log "Extracting"
  rm -rf "$LLAMA_DIR"
  mkdir -p "$LLAMA_DIR"
  tar -xzf "$archive" -C "$LLAMA_DIR" --strip-components=1

  chmod +x "$LLAMA_DIR"/llama-* 2>/dev/null || true
  return 0
}

# --- Source path -----------------------------------------------------------
install_source() {
  local backend="$1"
  local tag="$2"

  local cmake_flags=(-DGGML_NATIVE=ON -DGGML_BLAS=ON -DGGML_BLAS_VENDOR=OpenBLAS)
  case "$backend" in
    cpu) ;;
    cuda)
      if ! command -v nvcc >/dev/null 2>&1; then
        err "Backend cuda requested but nvcc not found. Install CUDA toolkit, then re-run."
        return 1
      fi
      cmake_flags+=(-DGGML_CUDA=ON)
      ;;
    *)
      err "Source build only supports cpu and cuda here; got backend=$backend."
      return 1
      ;;
  esac

  local missing=()
  command -v cmake >/dev/null 2>&1 || missing+=(cmake)
  command -v gcc   >/dev/null 2>&1 || missing+=(build-essential)
  command -v git   >/dev/null 2>&1 || missing+=(git)
  dpkg -s libcurl4-openssl-dev >/dev/null 2>&1 || missing+=(libcurl4-openssl-dev)
  dpkg -s libopenblas-dev      >/dev/null 2>&1 || missing+=(libopenblas-dev)

  if [[ ${#missing[@]} -gt 0 ]]; then
    log "Source build needs: ${missing[*]}"
    if confirm "Install via apt?"; then
      apt_install "${missing[@]}"
    else
      err "Cannot build from source without: ${missing[*]}"
      return 1
    fi
  fi

  if [[ -d "$LLAMA_SRC_DIR/.git" ]]; then
    log "Updating llama.cpp source tree to $tag"
    git -C "$LLAMA_SRC_DIR" fetch --tags --quiet origin
    git -C "$LLAMA_SRC_DIR" checkout --quiet "$tag"
  else
    log "Cloning llama.cpp at $tag"
    git clone --depth 1 --branch "$tag" "https://github.com/${LLAMA_REPO}.git" "$LLAMA_SRC_DIR"
  fi

  log "Configuring (${cmake_flags[*]})"
  cmake -S "$LLAMA_SRC_DIR" -B "$LLAMA_SRC_DIR/build" "${cmake_flags[@]}" >/dev/null

  log "Building llama-server"
  cmake --build "$LLAMA_SRC_DIR/build" -j --target llama-server

  rm -rf "$LLAMA_DIR"
  mkdir -p "$LLAMA_DIR"
  cp -a "$LLAMA_SRC_DIR/build/bin/." "$LLAMA_DIR/"
  return 0
}

# --- Model -----------------------------------------------------------------
fetch_model() {
  if [[ -f "$MODELS_DIR/$MODEL_FILE" ]]; then
    log "Model already present: $MODELS_DIR/$MODEL_FILE"
    return 0
  fi
  log "Downloading model: $MODEL_FILE ($MODEL_SIZE_NOTE)"
  mkdir -p "$MODELS_DIR"
  curl -fL --progress-bar -o "$MODELS_DIR/$MODEL_FILE" "$MODEL_URL"
}

# --- Main ------------------------------------------------------------------
main() {
  log "poltergeist install-context"

  ensure_base_deps

  log "Fetching latest llama.cpp release info"
  fetch_release_json
  local tag; tag=$(latest_tag)
  if [[ -z "$tag" ]]; then
    err "Could not determine latest release tag from $LLAMA_RELEASES_API"
    exit 1
  fi
  note "Latest tag: $tag"

  local backend; backend=$(detect_backend)
  if [[ -n "${BACKEND:-}" ]]; then
    note "Backend: $backend (forced via env)"
  else
    note "Backend: $backend (detected)"
  fi

  local installed_tag="" installed_backend=""
  [[ -f "$VERSION_FILE" ]] && installed_tag=$(cat "$VERSION_FILE" 2>/dev/null || true)
  [[ -f "$BACKEND_FILE" ]] && installed_backend=$(cat "$BACKEND_FILE" 2>/dev/null || true)

  if [[ "$installed_tag" == "$tag" \
        && "$installed_backend" == "$backend" \
        && -x "$LLAMA_DIR/llama-server" ]]; then
    log "llama.cpp $tag ($backend) already installed (skipping)"
  else
    if install_prebuilt "$backend" "$tag"; then
      :
    else
      log "No prebuilt for backend=$backend; falling back to source build"
      install_source "$backend" "$tag"
    fi
    printf '%s\n' "$tag" > "$VERSION_FILE"
    printf '%s\n' "$backend" > "$BACKEND_FILE"
  fi

  fetch_model

  # If we ran as root (via sudo), hand the files back to the calling user.
  if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" ]]; then
    chown -R "$SUDO_USER:$SUDO_USER" "$POLTERGEIST_HOME"
  fi

  log "Setup complete."
  echo
  echo "  llama.cpp:  $LLAMA_DIR ($tag, backend=$backend)"
  echo "  model:      $MODELS_DIR/$MODEL_FILE"
  echo
  echo "Run with:"
  echo "  src/run.sh"
}

main "$@"
