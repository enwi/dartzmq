#!/usr/bin/env bash
#
# Checks that an iOS app contains libzmq for the given architectures and that
# its symbols can be looked up at runtime.
#
# Usage: tool/check_ios_app.sh path/to/some.app arch...
set -euo pipefail

app=$1
shift
name=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$app/Info.plist")
binaries=("$app/$name")
framework=$app/Frameworks/dartzmq.framework/dartzmq
[ -f "$framework" ] && binaries+=("$framework")

for arch in "$@"; do
  found=0
  for binary in "${binaries[@]}"; do
    exports=$(xcrun dyld_info -arch "$arch" -exports "$binary" 2>/dev/null || true)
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
