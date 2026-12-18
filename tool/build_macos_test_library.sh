#!/usr/bin/env bash
#
# Creates build/test/libzmq.dylib from the bundled static library, so that the
# tests can be run on macOS without building an app.
set -euo pipefail
cd "$(dirname "$0")/.."

archive=macos/dartzmq/Frameworks/libdartzmq.a
if [ ! -f "$archive" ]; then
  echo "$archive is missing" >&2
  exit 1
fi

mkdir -p build/test
clang++ -dynamiclib -o build/test/libzmq.dylib -Wl,-force_load,"$archive" -w
echo "Created build/test/libzmq.dylib"
