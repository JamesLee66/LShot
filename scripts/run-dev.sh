#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT_DIR/scripts/bundle-app.sh" debug
pkill -x LShot 2>/dev/null || true
open "$ROOT_DIR/build/LShot.app"
