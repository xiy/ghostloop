#!/usr/bin/env bash
# Thin wrapper — delegates to ~/code/ghostloop/ghostloop.sh
# Project config lives in .ghostloop.json alongside this file.
set -u
GHOSTLOOP_BIN="${GHOSTLOOP_BIN:-"$HOME/code/ghostloop/ghostloop.sh"}"
if [ ! -f "$GHOSTLOOP_BIN" ]; then
  echo "Error: ghostloop not found at $GHOSTLOOP_BIN" >&2
  exit 1
fi
export ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "$GHOSTLOOP_BIN" "$@"
