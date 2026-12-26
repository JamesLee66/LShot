#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX15.5.sdk"
export CLANG_MODULE_CACHE_PATH="/tmp/lshot-clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="/tmp/lshot-spm-modcache"

swift run --disable-sandbox --cache-path /tmp/lshot-spm-cache \
  -Xswiftc -module-cache-path -Xswiftc /tmp/lshot-swift-modcache \
  -Xcc -fmodules-cache-path=/tmp/lshot-clang-cache \
  lshot-tests
