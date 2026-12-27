[![Discord](https://img.shields.io/discord/781219798931603527.svg?label=enwi&logo=discord&logoColor=ffffff&color=7389D8&labelColor=6A7EC2)](https://discord.gg/YxVyJWX62h)
[![GitHub tag (latest by date)](https://img.shields.io/github/v/tag/enwi/dartzmq?label=release)](https://github.com/enwi/dartzmq/releases)

# dartzmq
A simple dart zeromq implementation/wrapper around the libzmq C++ library

Throughput and latency between two processes, compared with [omq](https://github.com/paddor/omq.rs/tree/main/bindings/dart). See [Performance](#performance) for how they were measured and what they show.

![PUSH/PULL throughput in messages per second by message size, sync and async](doc/benchmark/throughput.svg)

![PUSH/PULL throughput in bytes per second by message size, sync and async](doc/benchmark/throughput-bytes.svg)

![REQ/REP median round trip in µs by message size, sync and async](doc/benchmark/latency.svg)


## Features
Currently supported:
- Creating sockets (`pair`,  `pub`,  `sub`,  `req`,  `rep`,  `dealer`,  `router`,  `pull`,  `push`,  `xPub`,  `xSub`,  `stream`)
    - Depending on the zeromq library also `server`, `client`, `radio`, `dish`, `channel`, `peer`, `raw`, `scatter` and `gather`
- Sending messages (of type `List<int>`, `String`, `ZFrame` or `ZMessage`)
- Bind (`bind(String address)`)
- Connect (`connect(String address)`)
- Curve (`setCurvePublicKey(String key)`, `setCurveSecretKey(String key)` and `setCurveServerKey(String key)`)
- Socket options (`setOption(int option, dynamic value)`)
- Receiving multipart messages (`ZMessage`) as soon as they arrive, without blocking the isolate
- Topic subscription for `sub` sockets (`subscribe(String topic)` and `unsubscribe(String topic)`)
- Monitoring socket states (`ZMonitor` and `MonitoredZSocket`)
- Asynchronous (`ZSocket`) and Synchronous (`ZSyncSocket`) sockets


## Getting started
The plugin bundles `libzmq` 4.3.5 with `libsodium` (CURVE) and the draft API for all supported platforms, so there are no extra setup steps unless you want to use your own binary:

| Platform | Architectures | Minimum version |
|---|---|---|
| Android | `arm64-v8a`, `armeabi-v7a`, `x86_64`, `x86` | API level 21 |
| iOS | `arm64`, simulators `arm64` and `x86_64` | 13.0 |
| Linux | `x86_64`, `aarch64` | glibc 2.25 |
| macOS | `arm64`, `x86_64` | 11.0 |
| Windows | `x64` | |

The tests run on Linux, macOS and Windows, and the example app is built for all platforms on every change.
If something does not work on your platform, please create an issue.

## Usage
Create context
```dart
final ZContext context = ZContext();
```

Create asynchronous socket
```dart
final ZSocket socket = context.createSocket(SocketType.req);
```

Create synchronous socket
```dart
final ZSyncSocket socket = context.createSyncSocket(SocketType.req);
```

Connect socket
```dart
socket.connect("tcp://localhost:5566");
```

Send message
```dart
socket.send([1, 2, 3, 4, 5]);

socket.sendString('My Message'); // Encoded as UTF-8

socket.sendFrame(ZFrame([1, 2, 3, 4, 5]));

var message = ZMessage();
message.add(ZFrame([1, 2, 3, 4, 5]));
message.add(ZFrame([6, 7, 8, 9, 10]));
socket.sendMessage(message, flags: ZMQ_DONTWAIT);
```

Receive `ZMessage`s
```dart
socket.messages.listen((message) {
    // Do something with message
});
```

Receive `ZFrame`s
```dart
socket.frames.listen((frame) {
    // Do something with frame
});
```


Receive payloads (`Uint8List`)
```dart
socket.payloads.listen((payload) {
    // Do something with payload
});
```

> NOTE: If you're trying to use req/rep pattern, consider using either a `ZSyncSocket` and call `socket.recv()` or a `ZSocket` of type `SocketType.dealer` instead.
> For the latter you need to add an empty ZFrame at the beginning of your ZMessage as identification.

Receive socket events
```dart
final MonitoredZSocket socket = context.createMonitoredSocket(SocketType.req);
socket.events.listen((event) {
    log('Received event ${event.event} with value ${event.value}');
});
```
```dart
final ZSocket socket = context.createSocket(SocketType.req);
final ZMonitor monitor = ZMonitor(
    context: context,
    socket: socket,
    event: ZMQ_EVENT_CONNECTED | ZMQ_EVENT_CLOSED, // Only listen for connected and closed events
);
monitor.events.listen((event) {
    log('Received event ${event.event} with value ${event.value}');
});
```

Destroy socket
```dart
socket.close();
```

Destroy monitor
```dart
monitor.close();
```

Destroy context
```dart
context.stop();
```

### Using a custom `libzmq` binary

The bundled binaries are built by GitHub Actions using [`native/build.sh`](native/build.sh) and [`native/build_windows.ps1`](native/build_windows.ps1), with the versions set in [`native/versions.env`](native/versions.env).
Adapt the scripts to your needs, for example to change the configure options, and run them to replace the bundled binaries.

A `libzmq` of your own, for example the one of your Linux distribution, has to be built with the draft API (`--enable-drafts` with autotools, `-DENABLE_DRAFTS=ON` with CMake), as dartzmq uses `zmq_poller` to receive messages. Without it, dartzmq fails on start with `Failed to lookup symbol 'zmq_poller_new'` ([#52](https://github.com/enwi/dartzmq/issues/52)).

`native/build.sh` applies the patches in [`native/patches`](native/patches) to libzmq. [`apple-select.patch`](native/patches/apple-select.patch) only changes macOS and iOS: libzmq checks for pending commands with `poll()`, which takes about 8 µs there, so the patch uses `select()` instead, which takes less than 1 µs. `select()` only supports file descriptors below 1024, so `poll()` is still used for all others.

#### Windows
Run `native/build_windows.ps1`, which requires Visual Studio with C++ support and CMake and replaces `native/win_x64/libzmq-v142-mt-4_3_5.dll`.

You can also place another shared library of `libzmq` next to your executable (for example `yourproject/build/windows/runner/Debug/libzmq-v142-mt-4_3_5.dll`).
> Make sure that `libzmq` is compiled using MSVC. If it is compiled using `clang` it will not work ([more info](https://flutterforum.co/t/windows-desktop-flutter-ffi-and-loading-the-clang-library/3842))

#### Linux
Run `native/build.sh linux`, which builds for the architecture of your computer and replaces `native/linux_<arch>/libzmq.so`.
Use an old distribution for building, as the library does not work with an older version of glibc than it was built with. GitHub Actions builds them using `manylinux_2_28`.

#### Android
The bundled binaries are built using NDK r28, which supports devices with 16 KB page size.
`libsodium` and the C++ standard library are linked statically, so `libzmq.so` is the only library you need.

Run `ANDROID_NDK_HOME=/path/to/ndk native/build.sh android`, which replaces the libraries in `native/jni`.

> Your app needs the `INTERNET` permission in `android/app/src/main/AndroidManifest.xml`. Flutter only adds it to debug and profile builds by default. Without it `libzmq` aborts the app as soon as a network socket is created.
> ```xml
> <uses-permission android:name="android.permission.INTERNET"/>
> ```

#### iOS
Run `native/build.sh ios`, which requires Xcode and replaces the XCFramework `ios/dartzmq/Frameworks/libzmq.xcframework` with the libraries for devices (`arm64`) and simulators (`arm64` and `x86_64`).
The right one is linked automatically.

#### macOS
Run `native/build.sh macos`, which requires Xcode and replaces the universal (`arm64` and `x86_64`) library `macos/dartzmq/Frameworks/libdartzmq.a`.
It contains `libzmq` and `libsodium` without debug symbols, which would make up most of its size.

## Running the tests
The tests use the bundled `libzmq` binaries and run on your computer without a device:
- Windows: `dart test`
- Linux: `LD_LIBRARY_PATH=native/linux_x86_64 dart test`
- macOS: `tool/build_macos_test_library.sh && dart test`

## Performance
Measured with the [benchmark](#running-the-benchmark) between two processes over TCP loopback on an M1 Max (macOS 15.7, Dart 3.13.4, AOT), 3 s per point after 1 s of warmup. For comparison the same benchmark was ported to [omq](https://github.com/paddor/omq.rs/tree/main/bindings/dart) 0.1.6, a ZeroMQ implementation in Rust, and each side was also run against the other library, so that sending and receiving can be told apart. A line `dartzmq ← omq` is dartzmq receiving from omq's sender (or sending requests to omq's echo server).

| | 16 B sync | 16 B async | 4 KiB sync | 4 KiB async | round trip sync | round trip async |
|---|---|---|---|---|---|---|
| dartzmq ← dartzmq | 6.73M/s | 5.07M/s | 593k/s | 522k/s | 37 µs | 58 µs |
| dartzmq ← omq | 6.98M/s | 5.00M/s | 588k/s | 575k/s | 39 µs | 61 µs |
| omq ← omq | 11.47M/s | 8.69M/s | 1.10M/s | 1.07M/s | 38 µs | 58 µs |
| omq ← dartzmq | 7.77M/s | 8.03M/s | 550k/s | 523k/s | 40 µs | 58 µs |
| dartzmq 1.0.0 ← dartzmq | 3.34M/s | 125k/s | 468k/s | 107k/s | 59 µs | 117 µs |

Round trips are the median with 16 B messages. What this shows:
- Round trips take as long with dartzmq as with omq, sync as well as async.
- Up to 32 B, receiving is the limit: omq receives about 8M messages per second from dartzmq, while dartzmq receives about 7M with a `ZSyncSocket` and 5M with a `ZSocket`, from itself as well as from omq.
- From 2 KiB on, sending is the limit: dartzmq sends about 2 to 2.8 GB/s, to omq as well as to itself, and receives up to about 3 GB/s from omq. omq reaches about 4.5 to 4.8 GB/s. Receiving 32 KiB messages from omq varies a lot between runs and within a run, with a `ZSocket` as well as a `ZSyncSocket`. This comes from libzmq on macOS: together with its header, every received message is a little larger than 32 KiB, which macOS allocates in a way that frees memory back to the system for each message and slows down libzmq's I/O thread. 32000 byte messages from omq are received at a steady 4.1 to 4.7 GB/s.
- The bundled libzmq for macOS and iOS is [patched](#using-a-custom-libzmq-binary) to check for pending commands with `select()` instead of `poll()`, which takes about 8 µs on Apple platforms. Without the patch, round trips take 60 µs sync and 115 µs async, and small messages are received about 40 % slower. Only receiving messages of 2 to 16 KiB from omq is faster without the patch, by up to about a third.
- `dartzmq 1.0.0 ← dartzmq` is the release 1.0.0 against its own peer, for comparison, with the unpatched libzmq it was released with. After every message it received for a `ZSocket`, it checked `ZMQ_EVENTS`, which took those 8 µs and capped async receiving at about 120k messages per second, whatever their size. Since 1.0.1 this check is only made once no message is left, and takes less than 1 µs with the patch, which makes async receiving up to 40 times faster. Receiving from a `ZSyncSocket` was never affected; it is up to twice as fast now for small messages, as sending and receiving got cheaper since, also for its peer.

The results are in [`benchmark/results`](benchmark/results).

## Running the benchmark
[`benchmark/bench.dart`](benchmark/bench.dart) measures PUSH/PULL throughput and REQ/REP latency between two processes over TCP loopback, receiving both from a `ZSocket` and a `ZSyncSocket`. Like the tests it uses the bundled `libzmq`:
```sh
dart compile exe benchmark/bench.dart -o build/bench
build/bench --duration=1 --warmup=0.2
```

`--json` prints one result per line instead of tables, as in [`benchmark/results`](benchmark/results). To run another program as the other side, set `BENCH_PEER` to its path: it has to understand the same `peer` commands as the benchmark. The charts above are drawn from the results with:
```sh
dart run benchmark/chart.dart
```

<!-- ## Additional information
Tell users more about the package: where to find more information, how to 
contribute to the package, how to file issues, what response they can expect 
from the package authors, and more. -->
