## 1.0.1

### Performance
- Receive messages of a `ZSocket` up to 24 times faster: `ZMQ_EVENTS` is only checked once no message is left instead of after every message, which capped receiving at about 120k messages per second. Together with the changes below, async receiving is up to 40 times faster than with 1.0.0
- Send and receive small messages up to 83 % faster: the data of a sent message is copied only once, the memory of received messages is reused and functions that never block are called as leaf calls
- macOS and iOS: the bundled `libzmq` checks for pending commands with `select()` instead of `poll()`, which takes about 8 µs on Apple platforms. This halves the time of a round trip, to 37 µs with a `ZSyncSocket` and 58 µs with a `ZSocket` on an M1 Max. `poll()` is still used for file descriptors from 1024 on, which `select()` does not support

### Platforms
- iOS: the plugin supports Swift Package Manager. The bundled libraries are an XCFramework now, which CocoaPods uses as well
- iOS: build for `arm64` simulators, which were excluded although the bundled library supports them

### Example
- iOS: migrate the project to the UIScene lifecycle and to Swift Package Manager, which raises the minimum iOS version of the example to 15.0
- Remove outdated notes about copying libraries and fix the socket type in the README

### Development
- Add a benchmark of throughput and latency, which can also run against another implementation like [omq](https://github.com/paddor/omq.rs), and show its results in the README
- Test that REQ and REP sockets can be listened to
- CI checks that the iOS app exports the symbols of `libzmq`, for devices and simulators

## 1.0.0

### Breaking changes
- `sendString` encodes strings as UTF-8. It used to truncate every UTF-16 code unit to a single byte, which corrupted all characters outside of Latin-1. This also changes the bytes sent for non-ASCII Latin-1 characters like `é`
- Error codes depend on the platform and are available as `constants.EAGAIN`, `constants.EINTR` etc. instead of top-level constants
- The synchronous factory is called `createSyncSocket`
- macOS: the plugin supports Swift Package Manager and CocoaPods and requires macOS 11.0 (was 10.11)
- iOS: requires iOS 13.0 (was 11.0)

### Receiving messages
- Messages are received as soon as they arrive instead of up to one second later ([#4](https://github.com/enwi/dartzmq/issues/4)). A helper isolate waits for all sockets that are listened to, including the thread safe draft sockets, and notifies the isolate that owns them
- `ZContext.stop()` also completes if no socket is listened to

### Fixes
- Create the correct type of socket for the draft socket types `channel`, `peer`, `scatter` and `gather`, whose numbers did not match libzmq
- Creating a monitor for all events (`ZMQ_EVENT_ALL`) failed with `EINVAL`
- Monitored sockets use unique inproc endpoints, so monitors do not collide
- Windows: use the errno values of the C runtime, so that expected errors like `EAGAIN` and `EINTR` are handled
- Retry `ZSyncSocket.recv` when `zmq_msg_recv` is interrupted (`EINTR`)
- `setOption` accepts `String`, `int` or `bool` values

### Platforms
- All bundled binaries are built by GitHub Actions and contain `libzmq` 4.3.5 and `libsodium` 1.0.22 with CURVE and the draft API. This adds CURVE to iOS
- macOS: add full desktop support with bundled universal (`arm64` and `x86_64`) binaries, and fix release builds and archives, which did not contain the `libzmq` symbols ([#53](https://github.com/enwi/dartzmq/issues/53))
- Android: rebuild `libzmq` 4.3.5 with NDK r28c and `libsodium` 1.0.22, aligned to 16 KB pages as required by Google Play. `libsodium` and the C++ standard library are linked statically, so `libzmq.so` is the only bundled library
- Android: remove the Kotlin Gradle plugin, which future versions of Flutter do not support for plugins without Kotlin code, declare a namespace and use `compileSdk` 35 and `minSdk` 21
- Linux: bundle a binary for `aarch64` and rename the folder of the `x86_64` one to `native/linux_x86_64`. Both only depend on glibc 2.25 or newer
- Reduce the size of the package, so that it can be published again

### Example
- Update the Gradle setup to the versions used by new Flutter apps and add the `INTERNET` permission, without which Android release builds crash
- Add a macOS runner

### Development
- Add tests, which run on Linux, macOS and Windows and check the bundled binaries, and build the example for all platforms using GitHub Actions
- Add `native/build.sh` and `native/build_windows.ps1`, which build `libzmq` with `libsodium` and the draft API for all platforms and are tested on every change
- Fix all analyzer infos
- Update the README: supported platforms, building your own binaries and running the tests

## 1.0.0-dev.17

### Fix some code and documentation issues
- Improve readme
- Improve example
- Fix some static analysis issues


## 1.0.0-dev.16

### Refactor sockets
- Refactor sockets to also have synchronized ones (`ZSyncSocket`)
- Refactor send functions to use single `flags` parameter instead of multiple boolean parameters
- Add new draft socket types `server`, `client`, `radio`, `dish`, `channel`, `peer`, `raw`, `scatter` and `gather`
- Do not log error when library could not be loaded


## 1.0.0-dev.15

### Use `Dealer` instead of `Req` socket in example
- Resolve exceptions caused by synchronous `Req` socket by using asynchronous `Dealer` socket
- Improve python example by using async `Router` socket and making it interruptible


## 1.0.0-dev.14

### Update binaries
- Update android binaries to NDK r25c
- Improve python example echo server


## 1.0.0-dev.13

### Add dontwait to socket send functions
- Add `DONTWAIT` flag option to socket send functions (thanks @izludec)
- Add documentation on which socket methods might throw an exception


## 1.0.0-dev.12

### Add socket monitoring capability
- Add ZMonitor to receive socket state events
- Add MonitoredZSocket which receives socket state events
- Update example to display socket state and value


## 1.0.0-dev.11

### Update binaries
- Update android binaries to NDK r25
- Include android x86_64 binaries
- Move android binaries to `native/jni`
- Ignore `EINTR` in some places


## 1.0.0-dev.10

### Bugfix and code cleanup
- Fix bug where empty frames are seen as invalid ones
- Reduce scope of `hasMore` variable
- Split library code into smaller parts
- Make `_bindings` global and load library directly
- Add `sendString` convenience function


## 1.0.0-dev.9

### Include binaries for Android and Windows to streamline usage
- Add `libzmq` binaries for Android
- Add `libzmq` binaries for Windows
- Add counter to example and ip address of host machine


## 1.0.0-dev.8

### Remove flutter dependencies
- Remove flutter dependencies (`environment`, `sdk`, `flutter_test`, `flutter_lint`)
- Bump example dependencies


## 1.0.0-dev.7

### Minor documentation improvements
- Fix rename of `SocketMode` to `SocketType` in README
- Add receiving messages (`ZMessage`, `ZFrame` and payloads) to README and example
- Override `toString` function in `ZMessage` and `ZFrame` for better debugging experience


## 1.0.0-dev.6

### Free pointers before throwing a ZeroMQException
- Free pointers before throwing a ZeroMQException
- Add return code to `zmq_setsockopt` function
- Add return code check to `ZSocket.setOption` function
- Add `zmq_has` function for checking supported capabilities
- Add helper functions for `zmq_has`


## 1.0.0-dev.5

### Fix destroying poller and loading shared library
- Rename `SocketMode` to `SocketType`
- Add some steps on how to use dartzmq on Android
- Address warnings in bindings.dart
- Fix destroying poller (use **poller instead of *poller)
- Add more class documentation
- Fix loading shared library for orher platforms
- Extend error messages
- Add more socket options


## 1.0.0-dev.4

### Fix heap corruption due to wrong usage of `malloc.allocate`
- Use periodic timer to poll sockets every second
- Poll all messages on socket instead of one for each event to not loose messages
- Reuse zeromq message pointer
- Improve return code handling
- Rename `_isActive` of `ZContext` to `_shutdown`
- Rename `_handle` and `_zmq` of `ZSocket` to `_socket` and `_context`
- Add stream for `ZFrames` to `ZSocket`
- Always show error code in `ZeroMQException`
- Fix pubspec of example


## 1.0.0-dev.3

### Add example, subscriptions for `sub` sockets and code cleanup
- Add minimal working example
- Rename `ZmqSocket` to `ZSocket`
- Rename `ZeroMQ` to `ZContext`
- Rename `ZeroMQBindings` tor `ZMQBindings`
- Add `subscribe(String topic)` and `unsubscribe(String topic)` to manage subscriptions of `sub` sockets


## 1.0.0-dev.2

### Add support for multipart messages
- Rename `Message` to `ZFrame`
- Add `ZMessage` as a queue of `ZFrame`'s
- Receive messages as `ZMessage` instead of `Message`(`ZFrame`)
- Reduce minimum SDK version to `2.13.0`


## 1.0.0-dev.1

### Add crude implementation of libzmq
- Creating sockets (pair,  pub,  sub,  req,  rep,  dealer,  router,  pull,  push,  xPub,  xSub,  stream)
- Sending messages (of type `List<int>`)
- Bind (`bind(String address)`)
- Connect (`connect(String address)`)
- Curve (`setCurvePublicKey(String key)`, `setCurveSecretKey(String key)` and `setCurveServerKey(String key)`)
- Socket options (`setOption(int option, String value)`)