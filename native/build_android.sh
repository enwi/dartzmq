#!/usr/bin/env bash
#
# Builds libzmq for all Android ABIs and places it in native/jni.
# libsodium and the C++ standard library are linked statically, so that
# libzmq.so is the only library that has to be bundled.
#
# Usage: ANDROID_NDK_HOME=/path/to/ndk native/build_android.sh [build directory]
#
# Requires NDK r28 or newer, curl and make.
set -euo pipefail

ZMQ_VERSION=4.3.5
ZMQ_SHA256=6653ef5910f17954861fe72332e68b03ca6e4d9c7160eb3a8de5a5a913bfab43
SODIUM_VERSION=1.0.22
SODIUM_SHA256=adbdd8f16149e81ac6078a03aca6fc03b592b89ef7b5ed83841c086191be3349
API=21
JOBS=${JOBS:-3} # per ABI, all ABIs are built in parallel

: "${ANDROID_NDK_HOME:?Please set ANDROID_NDK_HOME}"
output=$(cd "$(dirname "$0")" && pwd)/jni
build=${1:-$(mktemp -d)}
mkdir -p "$build"
build=$(cd "$build" && pwd)
toolchain=$(echo "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin)

download() { # url sha256 file
  [ -f "$3" ] || curl -fsSL -o "$3" "$1"
  echo "$2  $3" | shasum -a 256 -c - >/dev/null || {
    echo "Wrong checksum: $3" >&2
    exit 1
  }
}

build_abi() { # abi host compiler-prefix
  local abi=$1 host=$2 dir=$build/$1
  export CC=$toolchain/$3$API-clang CXX=$toolchain/$3$API-clang++
  export AR=$toolchain/llvm-ar RANLIB=$toolchain/llvm-ranlib
  export STRIP=$toolchain/llvm-strip
  export CFLAGS="-O2 -fPIC" CXXFLAGS="-O2 -fPIC"
  export PKG_CONFIG_LIBDIR=$dir/prefix/lib/pkgconfig

  rm -rf "$dir"
  mkdir -p "$dir"
  tar xzf "$build/libsodium.tar.gz" -C "$dir"
  tar xzf "$build/zeromq.tar.gz" -C "$dir"

  cd "$dir"/libsodium-*/
  ./configure --host="$host" --prefix="$dir/prefix" \
    --disable-shared --enable-static --with-pic --disable-soname-versions
  make -j"$JOBS" install

  cd "$dir/zeromq-$ZMQ_VERSION"
  ./configure --host="$host" --prefix="$dir/prefix" \
    --disable-shared --enable-static --with-pic --enable-drafts \
    --with-libsodium --without-docs --disable-perf --disable-curve-keygen \
    --disable-libunwind --disable-libbsd --disable-Werror \
    sodium_CFLAGS="-I$dir/prefix/include" \
    sodium_LIBS="-L$dir/prefix/lib -lsodium"
  make -j"$JOBS" src/libzmq.la

  # Only export the C API
  echo '{ global: zmq_*; local: *; };' >"$dir/exports.map"
  local page_size=()
  case $abi in
    # Devices with 16 KB page size only exist for 64 bit
    arm64-v8a | x86_64) page_size=(-Wl,-z,max-page-size=16384) ;;
  esac
  "$CXX" -shared -static-libstdc++ -o "$dir/libzmq.so" \
    -Wl,-soname,libzmq.so -Wl,--no-undefined -Wl,--gc-sections \
    -Wl,--version-script="$dir/exports.map" ${page_size[@]+"${page_size[@]}"} \
    -Wl,--whole-archive src/.libs/libzmq.a -Wl,--no-whole-archive \
    "$dir/prefix/lib/libsodium.a" -llog
  "$STRIP" --strip-unneeded "$dir/libzmq.so"

  mkdir -p "$output/$abi"
  cp "$dir/libzmq.so" "$output/$abi/libzmq.so"
}

download "https://github.com/jedisct1/libsodium/releases/download/$SODIUM_VERSION-RELEASE/libsodium-$SODIUM_VERSION.tar.gz" \
  $SODIUM_SHA256 "$build/libsodium.tar.gz"
download "https://github.com/zeromq/libzmq/releases/download/v$ZMQ_VERSION/zeromq-$ZMQ_VERSION.tar.gz" \
  $ZMQ_SHA256 "$build/zeromq.tar.gz"

pids=()
abis=(arm64-v8a armeabi-v7a x86 x86_64)
build_abi arm64-v8a aarch64-linux-android aarch64-linux-android >"$build/arm64-v8a.log" 2>&1 & pids+=($!)
build_abi armeabi-v7a arm-linux-androideabi armv7a-linux-androideabi >"$build/armeabi-v7a.log" 2>&1 & pids+=($!)
build_abi x86 i686-linux-android i686-linux-android >"$build/x86.log" 2>&1 & pids+=($!)
build_abi x86_64 x86_64-linux-android x86_64-linux-android >"$build/x86_64.log" 2>&1 & pids+=($!)

failed=0
for i in "${!pids[@]}"; do
  if wait "${pids[$i]}"; then
    echo "${abis[$i]}: done"
  else
    echo "${abis[$i]}: failed, see $build/${abis[$i]}.log" >&2
    failed=1
  fi
done
exit $failed
