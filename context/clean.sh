#!/usr/bin/env bash
# clean.sh — Remove downloaded llama.cpp tarballs from vendor/.
# Leaves installed binaries, source clone, and models untouched.
set -euo pipefail

CALLER="${SUDO_USER:-$(whoami)}"
CALLER_HOME=$(getent passwd "$CALLER" | cut -d: -f6)
POLTERGEIST_HOME="${POLTERGEIST_HOME:-$CALLER_HOME/.poltergeist}"

shopt -s nullglob
archives=("$POLTERGEIST_HOME"/llama-*.tar.gz)
if [[ ${#archives[@]} -eq 0 ]]; then
  echo "No archives to remove."
  exit 0
fi
rm -v "${archives[@]}"
