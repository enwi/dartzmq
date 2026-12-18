#!/usr/bin/env bash
#
# Checks that an app contains libzmq for all architectures and that its symbols
# can be looked up at runtime.
#
# Usage: tool/check_macos_app.sh path/to/some.app
set -euo pipefail

app=$1
name=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$app/Contents/Info.plist")
binaries=("$app/Contents/MacOS/$name")
framework=$app/Contents/Frameworks/dartzmq.framework/dartzmq
[ -f "$framework" ] && binaries+=("$framework")

for arch in arm64 x86_64; do
  found=0
  for binary in "${binaries[@]}"; do
    exports=$(xcrun dyld_info -arch "$arch" -exports "$binary")
    if [[ $exports == *_zmq_poller_new* ]]; then
      found=1
    fi
  done
  if [ $found = 0 ]; then
    echo "$app does not export the symbols of libzmq for $arch" >&2
    exit 1
  fi
  echo "$arch: ok"
done
