[![Discord](https://img.shields.io/discord/781219798931603527.svg?label=enwi&logo=discord&logoColor=ffffff&color=7389D8&labelColor=6A7EC2)](https://discord.gg/YxVyJWX62h)
[![GitHub tag (latest by date)](https://img.shields.io/github/v/tag/enwi/dartzmq?label=release)](https://github.com/enwi/dartzmq/releases)

# dartzmq
A simple dart zeromq implementation/wrapper around the libzmq C++ library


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
Run `native/build.sh ios`, which requires Xcode and replaces `ios/Frameworks/libzmq.a` (devices, `arm64`) and `ios/Frameworks/libzmq_simulator.a` (simulators, `arm64` and `x86_64`).
The right one is linked automatically.

#### macOS
Run `native/build.sh macos`, which requires Xcode and replaces the universal (`arm64` and `x86_64`) library `macos/dartzmq/Frameworks/libdartzmq.a`.
It contains `libzmq` and `libsodium` without debug symbols, which would make up most of its size.

## Running the tests
The tests use the bundled `libzmq` binaries and run on your computer without a device:
- Windows: `dart test`
- Linux: `LD_LIBRARY_PATH=native/linux_x86_64 dart test`
- macOS: `tool/build_macos_test_library.sh && dart test`

## Running the benchmark
[`benchmark/bench.dart`](benchmark/bench.dart) measures PUSH/PULL throughput and REQ/REP latency between two processes over TCP loopback, receiving both from a `ZSocket` and a `ZSyncSocket`. Like the tests it uses the bundled `libzmq`:
```sh
dart compile exe benchmark/bench.dart -o build/bench
build/bench --duration=1 --warmup=0.2
```

<!-- ## Additional information
Tell users more about the package: where to find more information, how to 
contribute to the package, how to file issues, what response they can expect 
from the package authors, and more. -->
