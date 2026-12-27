#!/usr/bin/env bash
#
# Builds the bundled libzmq binaries including libsodium.
#
# Usage: native/build.sh <android|linux|macos|ios> [build directory]
#
# android  Requires ANDROID_NDK_HOME to be set to NDK r28 or newer
# linux    Builds for the architecture of the host. Use an old distribution, as
#          the binary does not work with an older glibc than it was built with
# macos    Requires Xcode
# ios      Requires Xcode
#
# Use native/build_windows.ps1 for Windows.
#
# The patches in native/patches are applied to libzmq. They only change the
# Apple platforms, which is why build_windows.ps1 does not apply them.
set -euo pipefail

platform=${1:?Please specify the platform}
root=$(cd "$(dirname "$0")/.." && pwd)
build=${2:-$(mktemp -d)}
mkdir -p "$build"
build=$(cd "$build" && pwd)
jobs=${JOBS:-3} # per target, all targets of a platform are built in parallel

# Sets ZMQ_VERSION, ZMQ_SHA256, SODIUM_VERSION and SODIUM_SHA256
source "$root/native/versions.env"

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi |
    cut -d' ' -f1
}

download() { # url sha256 file
  [ -f "$3" ] || curl -fsSL --retry 3 -o "$3" "$1"
  if [ "$(sha256 "$3")" != "$2" ]; then
    echo "Wrong checksum: $3" >&2
    exit 1
  fi
}

# Builds static libraries in $build/<name>/prefix/lib.
# The toolchain has to be set using environment variables.
build_static() { # name host
  local dir=$build/$1 host=$2
  rm -rf "$dir"
  mkdir -p "$dir"
  tar xzf "$build/libsodium.tar.gz" -C "$dir"
  tar xzf "$build/zeromq.tar.gz" -C "$dir"
  export PKG_CONFIG_LIBDIR=$dir/prefix/lib/pkgconfig

  cd "$dir"/libsodium-*/
  ./configure ${host:+--host="$host"} --prefix="$dir/prefix" --libdir="$dir/prefix/lib" \
    --disable-shared --enable-static --with-pic
  make -j"$jobs" install

  cd "$dir/zeromq-$ZMQ_VERSION"
  local patch
  for patch in "$root"/native/patches/*.patch; do
    patch -p1 <"$patch"
  done
  ./configure ${host:+--host="$host"} --prefix="$dir/prefix" --libdir="$dir/prefix/lib" \
    --disable-shared --enable-static --with-pic --enable-drafts \
    --with-libsodium --without-docs --disable-perf --disable-curve-keygen \
    --disable-libunwind --disable-libbsd --disable-Werror \
    sodium_CFLAGS="-I$dir/prefix/include" \
    sodium_LIBS="-L$dir/prefix/lib -lsodium"
  make -j"$jobs" src/libzmq.la
  cp src/.libs/libzmq.a "$dir/prefix/lib"
}

# Links libzmq.so from the static libraries, which only exports the C API
link_shared() { # name flags...
  local dir=$build/$1
  shift
  echo '{ global: zmq_*; local: *; };' >"$dir/exports.map"
  "$CXX" -shared -static-libstdc++ -o "$dir/libzmq.so" \
    -Wl,-soname,libzmq.so -Wl,--no-undefined -Wl,--gc-sections \
    -Wl,--version-script="$dir/exports.map" \
    -Wl,--whole-archive "$dir/prefix/lib/libzmq.a" -Wl,--no-whole-archive \
    "$dir/prefix/lib/libsodium.a" "$@"
  "${STRIP:-strip}" --strip-unneeded "$dir/libzmq.so"
}

build_android() { # abi host compiler-prefix flags...
  local abi=$1 toolchain
  toolchain=$(echo "${ANDROID_NDK_HOME:?Please set ANDROID_NDK_HOME}"/toolchains/llvm/prebuilt/*/bin)
  export CC=$toolchain/${3}21-clang CXX=$toolchain/${3}21-clang++
  export AR=$toolchain/llvm-ar RANLIB=$toolchain/llvm-ranlib STRIP=$toolchain/llvm-strip
  export CFLAGS="-O2" CXXFLAGS="-O2"
  build_static "$abi" "$2"
  link_shared "$abi" "${@:4}" -llog
  install -d "$root/native/jni/$abi"
  install -m 755 "$build/$abi/libzmq.so" "$root/native/jni/$abi/libzmq.so"
}

build_linux() {
  local arch
  arch=$(uname -m)
  export CC=${CC:-gcc} CXX=${CXX:-g++} CFLAGS="-O2" CXXFLAGS="-O2"
  build_static "linux_$arch" ""
  link_shared "linux_$arch" -static-libgcc -lpthread -lrt -ldl
  install -d "$root/native/linux_$arch"
  install -m 755 "$build/linux_$arch/libzmq.so" "$root/native/linux_$arch/libzmq.so"
}

build_apple() { # name sdk target
  local flags
  flags="-O2 -target $3 -isysroot $(xcrun --sdk "$2" --show-sdk-path)"
  export CC CXX CFLAGS=$flags CXXFLAGS=$flags LDFLAGS=$flags
  CC=$(xcrun --sdk "$2" --find clang)
  CXX=$(xcrun --sdk "$2" --find clang++)
  # config.sub does not know the targets of clang
  local host=x86_64-apple-darwin
  if [[ $3 == arm64* ]]; then
    host=aarch64-apple-darwin
  fi
  build_static "$1" $host
  # Merge and remove debug symbols
  libtool -static -no_warning_for_no_symbols -o "$build/$1/merged.a" \
    "$build/$1/prefix/lib/libzmq.a" "$build/$1/prefix/lib/libsodium.a"
  strip -S "$build/$1/merged.a" 2>/dev/null
}

# Runs the given functions in parallel and prints the log of failed ones
names=()
pids=()
start() { # name function arguments...
  local name=$1
  shift
  ("$@") >"$build/$name.log" 2>&1 &
  names+=("$name")
  pids+=($!)
}
finish() {
  local failed=0 i
  for i in "${!pids[@]}"; do
    if wait "${pids[$i]}"; then
      echo "${names[$i]}: done"
    else
      echo "${names[$i]}: failed"
      tail -n 50 "$build/${names[$i]}.log"
      failed=1
    fi
  done
  [ $failed = 0 ] || exit 1
}

download "https://github.com/jedisct1/libsodium/releases/download/$SODIUM_VERSION-RELEASE/libsodium-$SODIUM_VERSION.tar.gz" \
  "$SODIUM_SHA256" "$build/libsodium.tar.gz"
download "https://github.com/zeromq/libzmq/releases/download/v$ZMQ_VERSION/zeromq-$ZMQ_VERSION.tar.gz" \
  "$ZMQ_SHA256" "$build/zeromq.tar.gz"

case $platform in
android)
  # 16 KB pages are only used by 64 bit devices
  pages=-Wl,-z,max-page-size=16384
  start arm64-v8a build_android arm64-v8a aarch64-linux-android aarch64-linux-android $pages
  start armeabi-v7a build_android armeabi-v7a arm-linux-androideabi armv7a-linux-androideabi
  start x86 build_android x86 i686-linux-android i686-linux-android
  start x86_64 build_android x86_64 x86_64-linux-android x86_64-linux-android $pages
  finish
  ;;
linux)
  start linux build_linux
  finish
  ;;
macos)
  start macos-arm64 build_apple macos-arm64 macosx arm64-apple-macos11.0
  start macos-x86_64 build_apple macos-x86_64 macosx x86_64-apple-macos11.0
  finish
  output=$root/macos/dartzmq/Frameworks
  mkdir -p "$output"
  lipo -create "$build"/macos-{arm64,x86_64}/merged.a -output "$output/libdartzmq.a"
  ;;
ios)
  start ios-arm64 build_apple ios-arm64 iphoneos arm64-apple-ios13.0
  start ios-simulator-arm64 build_apple ios-simulator-arm64 iphonesimulator arm64-apple-ios13.0-simulator
  start ios-simulator-x86_64 build_apple ios-simulator-x86_64 iphonesimulator x86_64-apple-ios13.0-simulator
  finish
  # Devices and simulators both use arm64, so they are combined as XCFramework
  mkdir -p "$build/ios-device" "$build/ios-simulator"
  cp "$build/ios-arm64/merged.a" "$build/ios-device/libzmq.a"
  lipo -create "$build"/ios-simulator-{arm64,x86_64}/merged.a -output "$build/ios-simulator/libzmq.a"
  output=$root/ios/dartzmq/Frameworks/libzmq.xcframework
  rm -rf "$output"
  xcodebuild -create-xcframework -library "$build/ios-device/libzmq.a" \
    -library "$build/ios-simulator/libzmq.a" -output "$output"
  ;;
*)
  echo "Unknown platform: $platform" >&2
  exit 1
  ;;
esac
