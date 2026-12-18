import 'dart:ffi';
import 'dart:io';

import 'package:dartzmq/dartzmq.dart';
import 'package:test/test.dart';

/// Reason for skipping tests using asynchronous sockets on Windows
final String? skipAsync = Platform.isWindows
    ? 'EAGAIN is not recognized on Windows, as its value is wrong'
    : null;

/// Makes the bundled libzmq available, has to be called before using dartzmq.
void loadLibzmq() {
  if (Platform.isMacOS) {
    const path = 'build/test/libzmq.dylib';
    if (!File(path).existsSync()) {
      fail('$path is missing, run tool/build_macos_test_library.sh');
    }
    DynamicLibrary.open(File(path).absolute.path);
  } else if (Platform.isWindows) {
    final dll = File('native/win_x64/libzmq-v142-mt-4_3_5.dll');
    DynamicLibrary.open(dll.absolute.path);
  } else {
    // Has to be found by its name
    try {
      DynamicLibrary.open('libzmq.so');
    } on ArgumentError {
      fail(
        'libzmq.so not found, set LD_LIBRARY_PATH to the directory of the '
        'bundled library, e.g. native/linux_x86_64',
      );
    }
  }
}

int _nextId = 0;

/// Returns an unused inproc address
String inprocAddress() => 'inproc://test-${_nextId++}';

/// Returns an unused local TCP address
Future<String> tcpAddress() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return 'tcp://127.0.0.1:$port';
}

/// Creates a synchronous socket that is closed after the test and does not
/// block forever
ZSyncSocket syncSocket(ZContext context, SocketType type) {
  final socket = context.createSyncSocket(type)
    ..setOption(ZMQ_RCVTIMEO, 5000)
    ..setOption(ZMQ_LINGER, 0);
  addTearDown(socket.close);
  return socket;
}

/// Creates an asynchronous socket that is closed after the test
ZSocket asyncSocket(ZContext context, SocketType type) {
  final socket = context.createSocket(type)..setOption(ZMQ_LINGER, 0);
  addTearDown(socket.close);
  return socket;
}

/// Payloads of all frames of [message]
List<List<int>> payloads(ZMessage message) =>
    message.map((frame) => frame.payload.toList()).toList();
